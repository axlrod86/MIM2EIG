param(
    [Parameter(Mandatory=$true)]
    [string]$SchemaPath,

    [Parameter(Mandatory=$true)]
    [string]$DataPath,

    [string]$BaselineSchemaPath,
    [string]$BaselineDataPath,

    [string]$OutputDir = "tmp/MIM2EID"
)

$ErrorActionPreference = 'Continue'
Add-Type -AssemblyName System.Web

# Validate inputs
if (-not (Test-Path $SchemaPath)) { throw "Schema file not found: $SchemaPath" }
if (-not (Test-Path $DataPath)) { throw "Data file not found: $DataPath" }
if ($BaselineSchemaPath -and -not (Test-Path $BaselineSchemaPath)) { Write-Warning "Baseline schema not found: $BaselineSchemaPath — using heuristic mode" ; $BaselineSchemaPath = '' }
if ($BaselineDataPath -and -not (Test-Path $BaselineDataPath)) { Write-Warning "Baseline data not found: $BaselineDataPath — using heuristic mode" ; $BaselineDataPath = '' }

New-Item -ItemType Directory -Path $OutputDir -Force | Out-Null

Write-Host "=== MIM2EID Full Pipeline v3.2 (MPR-Centric) ==="
Write-Host "Schema: $SchemaPath"
Write-Host "Data: $DataPath"
Write-Host ""

function Get-MimAttr($fragment, $attrName) {
    if ($fragment -match "<AttributeName>$attrName</AttributeName>[^<]*<HasReference>[^<]*</HasReference>[^<]*<IsMultiValue>[^<]*</IsMultiValue>[^<]*<Value>([^<]*)</Value>") {
        return $Matches[1]
    }
    if ($fragment -match "(?s)<AttributeName>$attrName</AttributeName>.*?<Values>(.*?)</Values>") {
        $valBlock = $Matches[1]
        $vals = [regex]::Matches($valBlock, '<string>([^<]+)</string>') | ForEach-Object { $_.Groups[1].Value }
        return ($vals -join '|')
    }
    return ''
}

# v3.2: Parse a single MIM Sync Rule flow XML fragment (export-flow / import-flow) into structured rule(s).
function ConvertFrom-FlowXml {
    param([string]$flowXml, [string]$flowType)
    $rules = @()
    if (-not $flowXml) { return $rules }
    try {
        $decoded = [System.Web.HttpUtility]::HtmlDecode($flowXml)
        $flowMatches = [regex]::Matches($decoded, '(?s)<(export-flow|import-flow)([^>]*)>(.*?)</(?:export-flow|import-flow)>')
        foreach ($m in $flowMatches) {
            $tag = $m.Groups[1].Value
            $body = $m.Groups[3].Value
            $direction = if ($tag -eq 'export-flow') { 'Outbound' } else { 'Inbound' }
            $allowsNull = if ($m.Groups[2].Value -match 'allows-null="([^"]+)"') { $Matches[1] } else { '' }
            $srcAttr = ''; $srcConst = ''; $srcType = ''
            if ($body -match '(?s)<src>\s*<attr>([^<]+)</attr>\s*</src>') {
                $srcAttr = $Matches[1]; $srcType = 'Attribute'
            } elseif ($body -match '(?s)<src>([^<]*)</src>') {
                $srcConst = $Matches[1]; $srcType = if ($srcConst) { 'Constant' } else { 'None' }
            }
            $dest = if ($body -match '<dest>([^<]+)</dest>') { $Matches[1] } else { '' }
            $scoping = if ($body -match '(?s)<scoping>(.*?)</scoping>') { $Matches[1].Trim() } else { '' }
            $fnId = ''; $fnIsCustom = ''; $fnArgs = ''
            if ($body -match '(?s)<fn\s+id="([^"]+)"\s+isCustomExpression="([^"]+)">(.*?)</fn>') {
                $fnId = $Matches[1]; $fnIsCustom = $Matches[2]
                $argMatches = [regex]::Matches($Matches[3], '<arg>([^<]+)</arg>')
                $fnArgs = ($argMatches | ForEach-Object { $_.Groups[1].Value }) -join ', '
            }
            $isExpression = [bool]$fnId
            $isConditional = [bool]$scoping
            $expressionDisplay = if ($fnId) { "$fnId($fnArgs)" } else { '' }
            $rules += [PSCustomObject]@{
                FlowType = $flowType
                Direction = $direction
                Source = if ($srcAttr) { $srcAttr } else { $srcConst }
                SourceType = $srcType
                Destination = $dest
                IsExpression = $isExpression
                Expression = $expressionDisplay
                ExpressionIsCustom = ($fnIsCustom -eq 'true')
                IsConditional = $isConditional
                Condition = $scoping
                AllowsNull = $allowsNull
            }
        }
    } catch { }
    return ,$rules
}

# ===== PHASE 1: Schema =====
Write-Host "Phase 1/8: Parsing schema..."
$attrDefs = @{}
$objTypeDefs = @{}
$bindingList = [System.Collections.Generic.List[object]]::new()

$reader = [System.Xml.XmlReader]::Create($SchemaPath)
while ($reader.ReadToFollowing('ExportObject')) {
    $fragment = $reader.ReadOuterXml()
    if ($fragment -match '<ObjectType>AttributeTypeDescription</ObjectType>') {
        $guid = if ($fragment -match '<ObjectIdentifier>urn:uuid:([^<]+)</ObjectIdentifier>') { $Matches[1] } else { '' }
        $name = Get-MimAttr $fragment 'Name'
        $dt = Get-MimAttr $fragment 'DataType'
        $mv = Get-MimAttr $fragment 'Multivalued'
        if ($name -and $guid) { $attrDefs[$guid] = @{Name=$name; DataType=$dt; Multivalued=$mv} }
    }
    elseif ($fragment -match '<ObjectType>ObjectTypeDescription</ObjectType>') {
        $guid = if ($fragment -match '<ObjectIdentifier>urn:uuid:([^<]+)</ObjectIdentifier>') { $Matches[1] } else { '' }
        $name = Get-MimAttr $fragment 'Name'
        if ($name -and $guid) { $objTypeDefs[$guid] = $name }
    }
    elseif ($fragment -match '<ObjectType>BindingDescription</ObjectType>') {
        $attrGuid = Get-MimAttr $fragment 'BoundAttributeType'
        $objGuid = Get-MimAttr $fragment 'BoundObjectType'
        if ($attrGuid -match 'urn:uuid:(.+)') { $attrGuid = $Matches[1] }
        if ($objGuid -match 'urn:uuid:(.+)') { $objGuid = $Matches[1] }
        if ($attrGuid -and $objGuid) { $bindingList.Add(@{AttrGuid=$attrGuid; ObjGuid=$objGuid}) }
    }
}
$reader.Close()
Write-Host "  Attrs: $($attrDefs.Count) | ObjTypes: $($objTypeDefs.Count) | Bindings: $($bindingList.Count)"

# Build schema rows from bindings
$schemaRows = [System.Collections.Generic.List[object]]::new()
foreach ($b in $bindingList) {
    $aName = if ($attrDefs.ContainsKey($b.AttrGuid)) { $attrDefs[$b.AttrGuid].Name } else { "Unknown" }
    $oName = if ($objTypeDefs.ContainsKey($b.ObjGuid)) { $objTypeDefs[$b.ObjGuid] } else { "Unknown" }
    $dt = if ($attrDefs.ContainsKey($b.AttrGuid)) { $attrDefs[$b.AttrGuid].DataType } else { 'Unknown' }
    $mv = if ($attrDefs.ContainsKey($b.AttrGuid)) { $attrDefs[$b.AttrGuid].Multivalued } else { 'False' }
    $isCustom = $aName -match '^(Msc|MSC|Cust|Custom|Ext|X_)'
    $schemaRows.Add([PSCustomObject]@{
        AttributeName = $aName
        DataType = $dt
        Multivalued = if ($mv -eq 'True') { 'Yes' } else { 'No' }
        ObjectType = $oName
        IsCustom = if ($isCustom) { 'Yes' } else { 'No' }
        DeltaConfidence = if ($isCustom) { 'Likely Custom' } else { 'Built-in' }
        UsedInRequestMPR = 'No'
        UsedInSetTransitionMPR = 'No'
        UsedInSetFilter = 'No'
        UsedInSyncRule = 'No'
        UsedInWorkflow = 'No'
        Recommendation = ''
        Justification = ''
        Confidence = ''
    })
}
$customSchemaRows = [System.Collections.Generic.List[object]]::new()
foreach ($r in $schemaRows) { if ($r.IsCustom -eq 'Yes') { $customSchemaRows.Add($r) } }
Write-Host "  Schema rows: $($schemaRows.Count) | Custom: $($customSchemaRows.Count)"
Write-Host ""

# ===== PHASE 2: Data XML =====
Write-Host "Phase 2/8: Parsing data XML (streaming)..."
$mprs = [System.Collections.Generic.List[object]]::new()
$workflows = [System.Collections.Generic.List[object]]::new()
$sets = [System.Collections.Generic.List[object]]::new()
$syncRules = [System.Collections.Generic.List[object]]::new()
$mas = [System.Collections.Generic.List[object]]::new()
$guidToName = @{}

$reader = [System.Xml.XmlReader]::Create($DataPath)
$dataCount = 0
while ($reader.ReadToFollowing('ExportObject')) {
    $fragment = $reader.ReadOuterXml()
    $dataCount++
    if ($dataCount % 3000 -eq 0) { Write-Host "  ...$dataCount objects" }
    if ($fragment -notmatch '<ObjectType>(ManagementPolicyRule|WorkflowDefinition|Set|SynchronizationRule|ma-data)</ObjectType>') { continue }
    $objType = $Matches[1]

    switch ($objType) {
        'ManagementPolicyRule' {
            $dn = Get-MimAttr $fragment 'DisplayName'
            $mprTypeRaw = Get-MimAttr $fragment 'ManagementPolicyRuleType'
            $mprType = if ($mprTypeRaw -match 'Request') { 'Request' } else { 'SetTransition' }
            $disabled = Get-MimAttr $fragment 'Disabled'
            $grant = Get-MimAttr $fragment 'GrantRight'
            $actionType = Get-MimAttr $fragment 'ActionType'
            $actionParams = Get-MimAttr $fragment 'ActionParameter'
            $principalSet = Get-MimAttr $fragment 'PrincipalSet'
            $resCurrentSet = Get-MimAttr $fragment 'ResourceCurrentSet'
            $resFinalSet = Get-MimAttr $fragment 'ResourceFinalSet'
            $authNWf = Get-MimAttr $fragment 'AuthenticationWorkflowDefinition'
            $authZWf = Get-MimAttr $fragment 'AuthorizationWorkflowDefinition'
            $actionWf = Get-MimAttr $fragment 'ActionWorkflowDefinition'
            $guid = if ($fragment -match '<ObjectIdentifier>urn:uuid:([^<]+)</ObjectIdentifier>') { $Matches[1] } else { '' }
            if ($dn -and $guid) { $guidToName[$guid] = $dn }
            $mprs.Add([PSCustomObject]@{
                DisplayName=$dn; MPRType=$mprType; Disabled=$disabled; GrantRight=$grant
                ActionType=$actionType; ActionParameters=$actionParams
                PrincipalSet=$principalSet; ResourceCurrentSet=$resCurrentSet; ResourceFinalSet=$resFinalSet
                AuthenticationWorkflows=$authNWf; AuthorizationWorkflows=$authZWf; ActionWorkflows=$actionWf
                ObjectGuid=$guid
            })
        }
        'WorkflowDefinition' {
            $dn = Get-MimAttr $fragment 'DisplayName'
            $wfType = Get-MimAttr $fragment 'RequestPhase'
            if (-not $wfType) { $wfType = 'Action' }
            $xoml = Get-MimAttr $fragment 'XOML'
            $guid = if ($fragment -match '<ObjectIdentifier>urn:uuid:([^<]+)</ObjectIdentifier>') { $Matches[1] } else { '' }
            if ($dn -and $guid) { $guidToName[$guid] = $dn }
            $decodedXoml = if ($xoml) { [System.Web.HttpUtility]::HtmlDecode($xoml) } else { '' }
            $acts = [System.Collections.ArrayList]::new()
            $hasScript = 'No'
            $embeddedScripts = [System.Collections.ArrayList]::new()
            $syncRuleRefs = [System.Collections.ArrayList]::new()
            if ($decodedXoml) {
                if ($decodedXoml -match 'RunPowerShellScript') { [void]$acts.Add('RunPowerShellScript'); $hasScript='Yes' }
                if ($decodedXoml -match 'UpdateResources') { [void]$acts.Add('UpdateResources') }
                if ($decodedXoml -match 'CreateResource[^s]') { [void]$acts.Add('CreateResource') }
                if ($decodedXoml -match 'DeleteResources') { [void]$acts.Add('DeleteResources') }
                if ($decodedXoml -match 'GenerateUniqueValue') { [void]$acts.Add('GenerateUniqueValue') }
                if ($decodedXoml -match 'SendEmailNotification') { [void]$acts.Add('SendEmailNotification') }
                if ($decodedXoml -match 'RequestApproval|ApprovalActivity') { [void]$acts.Add('RequestApproval') }
                if ($decodedXoml -match 'FunctionActivity') { [void]$acts.Add('FunctionActivity') }
                if ($decodedXoml -match 'SynchronizationRuleScope|AddToSynchronizationRule') { [void]$acts.Add('AddToSyncRuleScope') }
                # Extract embedded PowerShell script bodies using AST-based analysis
                if ($hasScript -eq 'Yes') {
                    # Try XML parsing first for script body extraction
                    $scriptBodies = @()
                    try {
                        # Try namespace-agnostic element search for ScriptBody
                        $scriptMatches = [regex]::Matches($decodedXoml, '(?s)<[^>]*ScriptBody[^>]*>([^<]+)</|ScriptBody="([^"]*)"')
                        foreach ($sm in $scriptMatches) {
                            $body = if ($sm.Groups[1].Value) { $sm.Groups[1].Value } else { $sm.Groups[2].Value }
                            if ($body) { $scriptBodies += [System.Web.HttpUtility]::HtmlDecode($body) }
                        }
                        # Also try CDATA sections within ScriptBody elements
                        $cdataMatches = [regex]::Matches($decodedXoml, '(?s)ScriptBody[^>]*>\s*<!\[CDATA\[(.*?)\]\]>')
                        foreach ($cm in $cdataMatches) {
                            if ($cm.Groups[1].Value) { $scriptBodies += $cm.Groups[1].Value }
                        }
                    } catch { }
                    # Analyze each script body using PowerShell AST (safe, non-executing)
                    foreach ($scriptBody in ($scriptBodies | Select-Object -Unique)) {
                        if (-not $scriptBody -or $scriptBody.Length -lt 10) { continue }
                        $detectedCommands = @()
                        $scriptSummary = ''
                        try {
                            $tokens = $null; $parseErrors = $null
                            $ast = [System.Management.Automation.Language.Parser]::ParseInput($scriptBody, [ref]$tokens, [ref]$parseErrors)
                            $commands = $ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true) |
                                ForEach-Object { $_.GetCommandName() } | Where-Object { $_ } | Select-Object -Unique
                            $detectedCommands = @($commands)
                        } catch {
                            # Fallback: basic regex for cmdlet-like patterns
                            $detectedCommands = @([regex]::Matches($scriptBody, '\b([A-Z][a-z]+-[A-Z]\w+)\b') | ForEach-Object { $_.Groups[1].Value } | Select-Object -Unique)
                        }
                        # Classify detected commands into target system categories
                        $categories = [ordered]@{}
                        foreach ($cmd in $detectedCommands) {
                            switch -Regex ($cmd) {
                                'Get-AD|Set-AD|New-AD|Remove-AD|Enable-AD|Disable-AD|Unlock-AD|Move-AD|Rename-AD' { $categories['Active Directory'] = @($categories['Active Directory']) + $cmd }
                                'Get-Mailbox|Set-Mailbox|Enable-Mailbox|New-Mailbox|Get-EXO|Set-EXO|Connect-Exchange' { $categories['Exchange'] = @($categories['Exchange']) + $cmd }
                                'Connect-MgGraph|Get-Mg|Set-Mg|New-Mg|Update-Mg|Remove-Mg|Invoke-MgGraph' { $categories['Microsoft Graph'] = @($categories['Microsoft Graph']) + $cmd }
                                'Connect-AzureAD|Get-AzureAD|Set-AzureAD|New-AzureAD|Remove-AzureAD' { $categories['Azure AD (legacy)'] = @($categories['Azure AD (legacy)']) + $cmd }
                                'Connect-MsolService|Get-Msol|Set-Msol|New-Msol|Remove-Msol' { $categories['MSOnline (legacy)'] = @($categories['MSOnline (legacy)']) + $cmd }
                                'Invoke-RestMethod|Invoke-WebRequest' { $categories['REST API'] = @($categories['REST API']) + $cmd }
                                'Invoke-Sqlcmd|SqlConnection|SqlCommand' { $categories['SQL Database'] = @($categories['SQL Database']) + $cmd }
                                'Send-MailMessage|Send-MgUserMail' { $categories['Email/SMTP'] = @($categories['Email/SMTP']) + $cmd }
                                'Import-Csv|Export-Csv|Get-Content|Set-Content|Out-File' { $categories['File I/O'] = @($categories['File I/O']) + $cmd }
                                'Import-FIMConfig|Export-FIMConfig|Set-FIMObject|Get-FIMObject' { $categories['FIM/MIM Self-Reference'] = @($categories['FIM/MIM Self-Reference']) + $cmd }
                                'DirectorySearcher|DirectoryEntry|System\.DirectoryServices' { $categories['LDAP/DirectoryServices'] = @($categories['LDAP/DirectoryServices']) + $cmd }
                                'Add-ADGroupMember|Remove-ADGroupMember|Get-ADGroup|Get-ADGroupMember' { $categories['AD Group Management'] = @($categories['AD Group Management']) + $cmd }
                                default { $categories['Other'] = @($categories['Other']) + $cmd }
                            }
                        }
                        # Build summary from detected categories
                        $summaryParts = @()
                        foreach ($cat in $categories.Keys) {
                            if ($cat -eq 'Other') { continue }
                            $cmds = ($categories[$cat] | Where-Object { $_ } | Select-Object -Unique) -join ', '
                            $summaryParts += "$cat ($cmds)"
                        }
                        $scriptSummary = if ($summaryParts.Count -gt 0) { $summaryParts -join '; ' } else { 'Unrecognized command patterns' }
                        [void]$embeddedScripts.Add([PSCustomObject]@{
                            DetectedCommands = $detectedCommands
                            Categories = $categories
                            Summary = $scriptSummary
                        })
                    }
                }
                # Extract Sync Rule references from XOML
                if ('AddToSyncRuleScope' -in $acts) {
                    # Look for sync rule display names or GUIDs in the XOML
                    $srNameMatches = [regex]::Matches($decodedXoml, 'SynchronizationRuleId[^>]*>([^<]+)<|SynchronizationRuleId="([^"]*)"')
                    foreach ($srm in $srNameMatches) {
                        $srRef = if ($srm.Groups[1].Value) { $srm.Groups[1].Value } else { $srm.Groups[2].Value }
                        if ($srRef) { [void]$syncRuleRefs.Add($srRef.Trim()) }
                    }
                    # Also try matching by display name patterns
                    $srDnMatches = [regex]::Matches($decodedXoml, 'SynchronizationRule[^>]*DisplayName[^>]*>([^<]+)<|"SynchronizationRule[^"]*"[^>]*value="([^"]*)"')
                    foreach ($srm in $srDnMatches) {
                        $srRef = if ($srm.Groups[1].Value) { $srm.Groups[1].Value } else { $srm.Groups[2].Value }
                        if ($srRef -and $srRef -notin $syncRuleRefs) { [void]$syncRuleRefs.Add($srRef.Trim()) }
                    }
                }
            }
            $attrRefs = ''
            if ($decodedXoml) {
                $refs = [regex]::Matches($decodedXoml, '\[//Target/(\w+)\]|\[//Source/(\w+)\]') | ForEach-Object { if($_.Groups[1].Value){$_.Groups[1].Value}else{$_.Groups[2].Value} }
                $attrRefs = ($refs | Select-Object -Unique) -join ', '
            }
            $workflows.Add([PSCustomObject]@{
                DisplayName=$dn; WorkflowType=$wfType; Activities=($acts -join ', ')
                HasEmbeddedScript=$hasScript; ReferencedAttributes=$attrRefs
                ObjectGuid=$guid; HasSyncRuleScope=$(if('AddToSyncRuleScope' -in $acts){'Yes'}else{'No'})
                EmbeddedScripts=$embeddedScripts; SyncRuleRefs=$syncRuleRefs
            })
        }
        'Set' {
            $dn = Get-MimAttr $fragment 'DisplayName'
            $filter = Get-MimAttr $fragment 'Filter'
            $desc = Get-MimAttr $fragment 'Description'
            $guid = if ($fragment -match '<ObjectIdentifier>urn:uuid:([^<]+)</ObjectIdentifier>') { $Matches[1] } else { '' }
            if ($dn -and $guid) { $guidToName[$guid] = $dn }
            $memberType = if ($filter) { 'Criteria-based' } else { 'Manual' }
            $filterAttrs = ''
            if ($filter) {
                $decoded = [System.Web.HttpUtility]::HtmlDecode($filter)
                $filterAttrs = ([regex]::Matches($decoded, '/(\w+)[\[\]=\s]') | ForEach-Object { $_.Groups[1].Value } | Where-Object { $_ -notin @('Filter','ObjectType','Person','Group','Resource') } | Select-Object -Unique) -join ', '
            }
            $sets.Add([PSCustomObject]@{
                DisplayName=$dn; Description=$desc; MembershipType=$memberType
                Filter=$filter; ReferencedAttributes=$filterAttrs; ObjectGuid=$guid
            })
        }
        'SynchronizationRule' {
            $dn = Get-MimAttr $fragment 'DisplayName'
            $direction = Get-MimAttr $fragment 'FlowType'
            $connSys = Get-MimAttr $fragment 'ConnectedSystem'
            if (-not $connSys) { $connSys = Get-MimAttr $fragment 'ManagementAgentID' }
            $connObjType = Get-MimAttr $fragment 'ConnectedObjectType'
            $mvObjType = Get-MimAttr $fragment 'ILMObjectType'
            $precedence = Get-MimAttr $fragment 'Precedence'
            $createCs = Get-MimAttr $fragment 'CreateConnectedSystemObject'
            $createIlm = Get-MimAttr $fragment 'CreateILMObject'
            $discCs = Get-MimAttr $fragment 'DisconnectConnectedSystemObject'
            $outFilterBased = Get-MimAttr $fragment 'msidmOutboundIsFilterBased'
            $connFilter = Get-MimAttr $fragment 'ConnectorFilter'
            $outScopingFilter = Get-MimAttr $fragment 'msidmOutboundScopingFilter'
            $relCriteriaRaw = Get-MimAttr $fragment 'RelationshipCriteria'
            $guid = if ($fragment -match '<ObjectIdentifier>urn:uuid:([^<]+)</ObjectIdentifier>') { $Matches[1] } else { '' }
            if ($dn -and $guid) { $guidToName[$guid] = $dn }
            if ($connSys -match 'urn:uuid:(.+)') { $connSys = $Matches[1] }

            # --- Parse RelationshipCriteria (join keys) ---
            $relCriteria = [System.Collections.ArrayList]::new()
            if ($relCriteriaRaw) {
                try {
                    $decodedRel = [System.Web.HttpUtility]::HtmlDecode($relCriteriaRaw)
                    $condMatches = [regex]::Matches($decodedRel, '(?s)<condition>\s*<ilmAttribute>([^<]+)</ilmAttribute>\s*<csAttribute>([^<]+)</csAttribute>\s*</condition>')
                    foreach ($cm in $condMatches) {
                        [void]$relCriteria.Add([PSCustomObject]@{ MvAttr=$cm.Groups[1].Value; CsAttr=$cm.Groups[2].Value })
                    }
                } catch { }
            }

            # --- Parse PersistentFlow + InitialFlow + ConditionalFlowRules into structured flow rules ---
            $flowRules = [System.Collections.ArrayList]::new()
            # PersistentFlow + InitialFlow values come back from Get-MimAttr as '|'-joined strings
            $persistentRaw = Get-MimAttr $fragment 'PersistentFlow'
            $initialRaw = Get-MimAttr $fragment 'InitialFlow'
            $conditionalRaw = Get-MimAttr $fragment 'ConditionalFlowRules'
            foreach ($pf in ($persistentRaw -split '\|')) {
                if ($pf) { (ConvertFrom-FlowXml -flowXml $pf -flowType 'Persistent') | ForEach-Object { [void]$flowRules.Add($_) } }
            }
            foreach ($if_ in ($initialRaw -split '\|')) {
                if ($if_) { (ConvertFrom-FlowXml -flowXml $if_ -flowType 'Initial') | ForEach-Object { [void]$flowRules.Add($_) } }
            }
            foreach ($cf in ($conditionalRaw -split '\|')) {
                if ($cf) { (ConvertFrom-FlowXml -flowXml $cf -flowType 'Conditional') | ForEach-Object { [void]$flowRules.Add($_) } }
            }

            # Decode FlowType to readable direction
            $dirLabel = switch ($direction) { '0' { 'Inbound' } '1' { 'Outbound' } default { $direction } }

            $syncRules.Add([PSCustomObject]@{
                DisplayName=$dn; Direction=$direction; DirectionLabel=$dirLabel
                ConnectedSystem=$connSys
                ConnectedObjectType=$connObjType; MetaverseObjectType=$mvObjType
                Precedence=$precedence; ObjectGuid=$guid
                # --- NEW v3.2: Object Lifecycle Behavior ---
                CreatesConnectedSystemObject = ($createCs -eq 'True')
                CreatesMetaverseObject = ($createIlm -eq 'True')
                DisconnectsConnectedSystemObject = ($discCs -eq 'True')
                OutboundIsFilterBased = ($outFilterBased -eq 'True')
                ConnectorFilter = $connFilter
                OutboundScopingFilter = $outScopingFilter
                RelationshipCriteria = $relCriteria
                # --- NEW v3.2: Attribute Flow Rules ---
                FlowRules = $flowRules
                FlowRuleCount = $flowRules.Count
            })
        }
        'ma-data' {
            $dn = Get-MimAttr $fragment 'DisplayName'
            if (-not $dn) { $dn = Get-MimAttr $fragment 'Name' }
            $maType = Get-MimAttr $fragment 'MAType'
            $guid = if ($fragment -match '<ObjectIdentifier>urn:uuid:([^<]+)</ObjectIdentifier>') { $Matches[1] } else { '' }
            if ($dn -and $guid) { $guidToName[$guid] = $dn }
            $mas.Add([PSCustomObject]@{ DisplayName=$dn; MAType=$maType; ObjectGuid=$guid })
        }
    }
}
$reader.Close()
Write-Host "  Data: $dataCount objects | MPRs: $($mprs.Count) | WFs: $($workflows.Count) | Sets: $($sets.Count) | SRs: $($syncRules.Count) | MAs: $($mas.Count)"
Write-Host ""

# ===== PHASE 3: Delta (Heuristic) =====
Write-Host "Phase 3/8: Computing delta..."
$builtInMpr = @('General:','Administration:','Anonymous users can','Requestor validates','Filter Validation','Password Reset')
$builtInSet = @('All People','All Groups','All Resources','Administrators','All Requests','All Workflow','All Expected','All Conditional','All Criteria','All MA Data')
$builtInWf = @('Password Reset','Expiration','System ','Owner Approval','Filter Validation','Requestor Validation')

$customMprs = [System.Collections.Generic.List[object]]::new()
foreach ($m in $mprs) {
    $skip = $false
    foreach ($p in $builtInMpr) { if ($m.DisplayName -like "$p*") { $skip = $true; break } }
    if (-not $skip) { $customMprs.Add($m) }
}

$customWfs = [System.Collections.Generic.List[object]]::new()
foreach ($w in $workflows) {
    $skip = $false
    foreach ($p in $builtInWf) { if ($w.DisplayName -like "$p*") { $skip = $true; break } }
    if (-not $skip) { $customWfs.Add($w) }
}

$customSets = [System.Collections.Generic.List[object]]::new()
foreach ($s in $sets) {
    $skip = $false
    foreach ($p in $builtInSet) { if ($s.DisplayName -like "$p*" -or $s.DisplayName -eq $p) { $skip = $true; break } }
    if (-not $skip) { $customSets.Add($s) }
}

Write-Host "  Custom MPRs: $($customMprs.Count) | WFs: $($customWfs.Count) | Sets: $($customSets.Count) | Attrs: $($customSchemaRows.Count)"
Write-Host ""

# ===== PHASE 4: Dependency Graph =====
Write-Host "Phase 4/8: Building dependency graph..."
$edges = [System.Collections.Generic.List[object]]::new()

foreach ($m in $customMprs) {
    foreach ($wfField in @('AuthenticationWorkflows','AuthorizationWorkflows','ActionWorkflows')) {
        $wfRefs = $m.$wfField
        if ($wfRefs) {
            foreach ($ref in ($wfRefs -split '\|')) {
                $ref = $ref.Trim()
                if ($ref -match 'urn:uuid:(.+)') { $ref = $Matches[1] }
                $wfName = if ($guidToName.ContainsKey($ref)) { $guidToName[$ref] } else { $ref }
                $edges.Add([PSCustomObject]@{ SourceType='MPR'; SourceName=$m.DisplayName; EdgeType=$wfField.Replace('Workflows',''); TargetType='Workflow'; TargetName=$wfName })
            }
        }
    }
    foreach ($setField in @('PrincipalSet','ResourceCurrentSet','ResourceFinalSet')) {
        $setRef = $m.$setField
        if ($setRef) {
            if ($setRef -match 'urn:uuid:(.+)') { $setRef = $Matches[1] }
            $setName = if ($guidToName.ContainsKey($setRef)) { $guidToName[$setRef] } else { $setRef }
            $edges.Add([PSCustomObject]@{ SourceType='MPR'; SourceName=$m.DisplayName; EdgeType=$setField; TargetType='Set'; TargetName=$setName })
        }
    }
}
foreach ($sr in $syncRules) {
    $csRef = $sr.ConnectedSystem
    if ($csRef -and $guidToName.ContainsKey($csRef)) {
        $edges.Add([PSCustomObject]@{ SourceType='SyncRule'; SourceName=$sr.DisplayName; EdgeType='ConnectedSystem'; TargetType='MA'; TargetName=$guidToName[$csRef] })
    }
}
foreach ($wf in $customWfs) {
    if ($wf.HasSyncRuleScope -eq 'Yes') {
        $edges.Add([PSCustomObject]@{ SourceType='Workflow'; SourceName=$wf.DisplayName; EdgeType='AddsSyncRule'; TargetType='SyncRule'; TargetName='(see XOML)' })
    }
}
Write-Host "  Edges: $($edges.Count)"
Write-Host ""

# ===== PHASE 5: Cross-Reference =====
Write-Host "Phase 5/8: Cross-referencing attributes..."
$requestMprAttrs = @{}
$stMprAttrs = @{}
foreach ($m in $customMprs) {
    if ($m.ActionParameters) {
        foreach ($a in ($m.ActionParameters -split '[,|]')) {
            $a = $a.Trim()
            if ($a -and $a -ne '*') {
                if ($m.MPRType -eq 'Request') { $requestMprAttrs[$a] = $true } else { $stMprAttrs[$a] = $true }
            }
        }
    }
}
$setFilterAttrs = @{}
foreach ($s in $customSets) {
    if ($s.ReferencedAttributes) {
        foreach ($a in ($s.ReferencedAttributes -split ',')) { $a = $a.Trim(); if ($a) { $setFilterAttrs[$a] = $true } }
    }
}
$wfAttrs = @{}
foreach ($w in $customWfs) {
    if ($w.ReferencedAttributes) {
        foreach ($a in ($w.ReferencedAttributes -split ',')) { $a = $a.Trim(); if ($a) { $wfAttrs[$a] = $true } }
    }
}

foreach ($row in $customSchemaRows) {
    $n = $row.AttributeName
    if ($requestMprAttrs.ContainsKey($n)) { $row.UsedInRequestMPR = 'Yes' }
    if ($stMprAttrs.ContainsKey($n)) { $row.UsedInSetTransitionMPR = 'Yes' }
    if ($setFilterAttrs.ContainsKey($n)) { $row.UsedInSetFilter = 'Yes' }
    if ($wfAttrs.ContainsKey($n)) { $row.UsedInWorkflow = 'Yes' }
}
$inMpr = ($customSchemaRows | Where-Object { $_.UsedInRequestMPR -eq 'Yes' }).Count
$inSet = ($customSchemaRows | Where-Object { $_.UsedInSetFilter -eq 'Yes' }).Count
$inWf = ($customSchemaRows | Where-Object { $_.UsedInWorkflow -eq 'Yes' }).Count
Write-Host "  Attrs in MPR: $inMpr | Set: $inSet | WF: $inWf"
Write-Host ""

# ===== PHASE 6: Recommendations =====
Write-Host "Phase 6/8: Applying recommendations..."

# Helper: build structured FullRecommendation hashtable
function New-FullRec {
    param([string]$Title, [string]$Description, [string[]]$Steps, [string[]]$Details, [string]$Template, [string[]]$Limitations)
    return @{ Title = $Title; Description = $Description; Steps = $Steps; Details = $Details; Template = $Template; Limitations = $Limitations }
}

# Helper: get per-activity recommendation (for multi-activity workflows)
function Get-ActivityRecommendation {
    param([string]$Activity, [string]$TargetObjectContext, [string]$ReferencedAttributes)
    $isExternal = [bool]$TargetObjectContext
    switch -Regex ($Activity) {
        'RunPowerShellScript' {
            if ($isExternal) { return "Custom task extension (Logic App + Azure Automation Runbook) targeting external repository for '$TargetObjectContext'" }
            else { return 'Custom task extension (Logic App + Azure Automation Runbook) or direct Logic App HTTP actions for Graph API' }
        }
        'UpdateResources' {
            $attrs = if ($ReferencedAttributes) { " ($ReferencedAttributes)" } else { '' }
            if ($isExternal) { return "Custom task extension (Logic App HTTP PATCH) targeting external repository for '$TargetObjectContext'$attrs" }
            else { return "LCW custom task extension (Logic App HTTP PATCH to Graph API) or built-in LCW tasks (Add/Remove from group, Enable/Disable account)$attrs" }
        }
        'CreateResource' {
            if ($isExternal) { return "Custom task extension (Logic App HTTP POST) targeting external repository for '$TargetObjectContext'" }
            else { return 'LCW Joiner template with built-in tasks (Enable account, Generate TAP, Add to groups)' }
        }
        'DeleteResources' {
            if ($isExternal) { return "Custom task extension (Logic App HTTP DELETE) targeting external repository for '$TargetObjectContext'" }
            else { return 'LCW Leaver template (Disable account > Remove from groups > Delete after retention)' }
        }
        'GenerateUniqueValue' { return 'Inbound Provisioning API with SelectUniqueValue() expression function' }
        'SendEmailNotification' { return 'LCW built-in "Send email" task, or Logic App with Office 365 Outlook connector for rich HTML' }
        'RequestApproval' { return 'Access Package approval policy (single/multi-stage with configurable approvers and timeout)' }
        'AddToSyncRuleScope' { return 'LCW task: "Request user access package assignment" (maps SR provisioning scope to Access Package)' }
        'FunctionActivity' {
            if ($isExternal) { return "Custom task extension (Logic App) implementing MIMWAL function logic against external repository for '$TargetObjectContext'" }
            else { return 'Custom task extension (Logic App) implementing MIMWAL function logic with Graph API HTTP actions' }
        }
        default { return 'Manual review required - map to LCW custom task extension (Logic App)' }
    }
}

# Assign ComponentId to each object for cross-navigation
$cidCounter = 0
foreach ($row in $customSchemaRows) {
    $safeName = ($row.AttributeName -replace '[^a-zA-Z0-9_]','') 
    $row | Add-Member -NotePropertyName ComponentId -NotePropertyValue "attr-$($row.ObjectType)-$safeName" -Force
}
foreach ($m in $customMprs) { $m | Add-Member -NotePropertyName ComponentId -NotePropertyValue "mpr-$($m.ObjectGuid)" -Force }
foreach ($w in $customWfs) { $w | Add-Member -NotePropertyName ComponentId -NotePropertyValue "wf-$($w.ObjectGuid)" -Force }
foreach ($s in $customSets) { $s | Add-Member -NotePropertyName ComponentId -NotePropertyValue "set-$($s.ObjectGuid)" -Force }
foreach ($sr in $syncRules) { $sr | Add-Member -NotePropertyName ComponentId -NotePropertyValue "sr-$($sr.ObjectGuid)" -Force }

# --- Helper: Resolve full context for a Set by GUID (returns filter details, membership, description) ---
function Resolve-SetContext($setGuidOrUrn) {
    if (-not $setGuidOrUrn) { return $null }
    $g = ($setGuidOrUrn -replace 'urn:uuid:','').Trim()
    $setObj = $customSets | Where-Object { $_.ObjectGuid -eq $g } | Select-Object -First 1
    if (-not $setObj) { return $null }
    $ctx = [PSCustomObject]@{
        Name = $setObj.DisplayName
        MembershipType = $setObj.MembershipType
        Filter = ''
        FilterReadable = ''
        Attributes = $setObj.ReferencedAttributes
    }
    if ($setObj.Filter) {
        $decoded = [System.Web.HttpUtility]::HtmlDecode($setObj.Filter)
        # Extract XPath from the XML wrapper: <Filter xmlns...>XPATH</Filter>
        $xpath = $decoded
        if ($decoded -match '(?s)<Filter[^>]*>(.+?)</Filter>') {
            $xpath = $Matches[1].Trim()
        } elseif ($decoded -match '^\s*/') {
            $xpath = $decoded.Trim()
        }
        $ctx.Filter = $xpath.Substring(0, [Math]::Min(500, $xpath.Length))
        $ctx.FilterReadable = $xpath.Substring(0, [Math]::Min(500, $xpath.Length))
    }
    return $ctx
}

# --- Helper: Resolve Sync Rules referenced by a workflow ---
function Resolve-SyncRuleContext($wfObj) {
    if (-not $wfObj.SyncRuleRefs) { return @() }
    $results = @()
    foreach ($ref in ($wfObj.SyncRuleRefs -split '\|' | ForEach-Object { $_.Trim() } | Where-Object { $_ })) {
        $srObj = $syncRules | Where-Object { $_.DisplayName -eq $ref -or $_.ObjectGuid -eq $ref } | Select-Object -First 1
        if ($srObj) {
            $results += [PSCustomObject]@{
                Name = $srObj.DisplayName; Direction = $srObj.Direction
                ConnectedSystem = $srObj.ConnectedSystemName; ConnectedObjectType = $srObj.ConnectedObjectType
                MetaverseObjectType = $srObj.MetaverseObjectType
            }
        } else {
            $results += [PSCustomObject]@{ Name = $ref; Direction = ''; ConnectedSystem = ''; ConnectedObjectType = ''; MetaverseObjectType = '' }
        }
    }
    return $results
}

# --- Helper: Build a human-readable scope description from MPR context ---
function Build-ScopeDescription($mprObj) {
    $parts = @()
    $principalG = ($mprObj.PrincipalSet -replace 'urn:uuid:','').Trim()
    $resourceG = ($mprObj.ResourceCurrentSet -replace 'urn:uuid:','').Trim()
    $pName = if ($principalG -and $guidToName.ContainsKey($principalG)) { $guidToName[$principalG] } else { '' }
    $rName = if ($resourceG -and $guidToName.ContainsKey($resourceG)) { $guidToName[$resourceG] } else { '' }
    if ($pName) { $parts += "WHO: Members of '$pName'" }
    if ($rName) { $parts += "TARGET: Members of '$rName'" }
    if ($mprObj.ActionType) { $parts += "WHEN: $($mprObj.ActionType) operation" }
    if ($mprObj.ActionParameters) { $parts += "ATTRIBUTES: $($mprObj.ActionParameters)" }
    # Get the actual filter of the resource set
    $resSetCtx = Resolve-SetContext $mprObj.ResourceCurrentSet
    if ($resSetCtx -and $resSetCtx.Filter) { $parts += "RESOURCE SET FILTER: $($resSetCtx.FilterReadable)" }
    $prinSetCtx = Resolve-SetContext $mprObj.PrincipalSet
    if ($prinSetCtx -and $prinSetCtx.Filter) { $parts += "PRINCIPAL SET FILTER: $($prinSetCtx.FilterReadable)" }
    return ($parts -join "`n   ")
}

# Attribute recs
foreach ($row in $customSchemaRows) {
    $ot = $row.ObjectType
    $dt = $row.DataType
    $attrName = $row.AttributeName
    $isDateTime = $dt -match 'DateTime|Date'
    # Build description of what this attribute does in MIM
    $usageDesc = "Custom attribute '$attrName' (type: $dt) bound to '$ot' objects in MIM."
    $usageParts = @()
    if ($row.UsedInRequestMPR -eq 'Yes') { $usageParts += 'used in Request MPRs for permission grants' }
    if ($row.UsedInSetFilter -eq 'Yes') { $usageParts += 'referenced in Set filter criteria for dynamic membership' }
    if ($row.UsedInWorkflow -eq 'Yes') { $usageParts += 'read/written by Workflows' }
    if ($usageParts.Count -gt 0) { $usageDesc += " It is $($usageParts -join '; ')." }

    if ($ot -eq 'Person' -or $ot -eq 'User') {
        if ($row.UsedInRequestMPR -eq 'Yes') {
            $row.Recommendation = 'Custom Security Attribute with RBAC permissions'
            $row.Justification = 'Used in MPR granting permissions. CSAs support granular read/write RBAC.'
            $row.Confidence = 'Direct Equivalent'
            $dateTimeNote = ''
            $dateTimeDetail = @()
            if ($isDateTime) {
                $row.Recommendation = 'Custom Security Attribute (String type - DateTime not supported)'
                $row.Justification = 'Used in MPR for permissions. CSAs do not support DateTime type - store as ISO 8601 string.'
                $dateTimeNote = "IMPORTANT: Custom Security Attributes do not support the DateTime data type. Store the value as a String in ISO 8601 format (e.g., '2024-01-15T00:00:00Z') and handle date comparison logic in your application or policy layer."
                $dateTimeDetail = @("LIMITATION: CSAs only support String, Integer, and Boolean data types. DateTime values must be stored as String (ISO 8601 format).", "If date comparison is needed for access decisions, implement the logic in a Conditional Access custom control or Logic App evaluation.")
            }
            $row | Add-Member -NotePropertyName FullRec -NotePropertyValue (New-FullRec -Title 'Configure Custom Security Attribute' -Description $usageDesc -Steps @(
                '1. In Entra ID > Custom Security Attributes, create an Attribute Set for your MIM schema category.',
                "2. Add attribute '$attrName' with data type: $(if($isDateTime){'String (DateTime not natively supported - use ISO 8601 format)'}else{$dt}).",
                '3. Assign RBAC roles: Attribute Assignment Reader/Writer at the attribute set scope.',
                '4. Use Attribute Assignment Administrator role scoped to Administrative Units for granular delegation.',
                '5. Configure attribute values on target users via Graph API or Entra Portal.',
                $(if($dateTimeNote){$dateTimeNote}else{'6. Values can be predefined (picklist) or free-form depending on your governance needs.'})
            ) -Details (@(
                'CSAs support fine-grained RBAC: you can grant read or write at the attribute set or individual attribute level.',
                'Maximum 500 attribute sets with 500 attributes each. Values can be predefined (picklist) or free-form.',
                'CSAs are queryable in dynamic group rules and can be used in Conditional Access policies for attribute-based access control.'
            ) + $dateTimeDetail) -Template 'CSA') -Force
        } elseif ($row.UsedInSetFilter -eq 'Yes') {
            $row.Recommendation = 'On-Premises Extension or Schema Extension Attribute'
            $row.Justification = 'Used in dynamic Set filter. Extension attrs drive Dynamic Group rules.'
            $row.Confidence = 'Direct Equivalent'
            $dateTimeDetail = @()
            if ($isDateTime) {
                $row.Justification = 'Used in dynamic Set filter. Extension attrs support DateTime for Dynamic Group rules.'
                $dateTimeDetail = @("NOTE: Schema extension attributes DO support DateTime data type, which allows direct date-based comparisons in Dynamic Group rules (e.g., user.extension_appId_$attrName -ge '2024-01-01').")
            }
            $row | Add-Member -NotePropertyName FullRec -NotePropertyValue (New-FullRec -Title 'Configure Extension Attribute for Dynamic Groups' -Description $usageDesc -Steps @(
                '1. Option A: Use one of the 15 on-premises extension attributes (extensionAttribute1-15) synced via Entra Connect.',
                '2. Option B: Register a schema extension via Graph API on the User resource type.',
                "3. Populate the attribute '$attrName' value on users via HR provisioning, Connect sync, or Graph API.",
                '4. Create a Dynamic Security Group with membership rule using the extension attribute.',
                "5. Example rule: (user.extensionAttribute1 -eq ""ValueFromMIMFilter"") or for dates: (user.extension_appId_$attrName -ge ""2024-01-01"")"
            ) -Details (@(
                'On-premises extension attributes (1-15) are natively supported in dynamic group rules.',
                'Graph schema extensions are also supported in dynamic rules using the format: (user.extension_appId_attributeName -eq "value").',
                'Ensure the attribute is populated BEFORE creating the dynamic group to avoid membership delays.'
            ) + $dateTimeDetail) -Template 'ExtAttr') -Force
        } else {
            $row.Recommendation = 'Schema Extension Attribute'
            $row.Justification = 'Custom Person attr not in MPR/Set. Schema extensions store custom data.'
            $row.Confidence = 'Direct Equivalent'
            $dateTimeDetail = @()
            if ($isDateTime) {
                $dateTimeDetail = @("Schema extensions support DateTime data type natively. The value can be stored and queried as a proper date via Microsoft Graph.")
            }
            $row | Add-Member -NotePropertyName FullRec -NotePropertyValue (New-FullRec -Title 'Register Schema Extension Attribute' -Description $usageDesc -Steps @(
                '1. Register an application in Entra ID to own the schema extension.',
                "2. Use Graph API POST /applications/{id}/extensionProperties to create '$attrName' with dataType '$(if($isDateTime){'DateTime'}else{$dt})'.",
                "3. The attribute name follows the pattern: extension_{appId_no_hyphens}_$attrName.",
                '4. Write values via Graph API PATCH /users/{id} with the extension property.',
                '5. Migrate existing MIM attribute values to the new extension property.'
            ) -Details (@(
                'Schema extensions support String, Integer, DateTime, Binary data types.',
                'Maximum 100 extension properties per application registration.',
                'Values are readable/writable via Microsoft Graph and appear in user exports.'
            ) + $dateTimeDetail) -Template 'SchemaExt') -Force
        }
    } elseif ($ot -eq 'Group') {
        $row.Recommendation = 'Schema Extension Attribute'
        $row.Justification = 'CSAs not supported on Groups. Use Graph schema extensions.'
        $row.Confidence = 'Direct Equivalent'
        $row | Add-Member -NotePropertyName FullRec -NotePropertyValue (New-FullRec -Title 'Schema Extension for Groups' -Description $usageDesc -Steps @(
            '1. Custom Security Attributes are NOT supported on Group objects in Entra ID.',
            "2. Register an application and create extension property '$attrName' targeting the Group resource.",
            '3. Use Graph API to read/write the extension value on group objects.',
            '4. For dynamic group membership based on this attribute, use open extensions with automation.'
        ) -Details @(
            'Group schema extensions follow same naming as user extensions: extension_{appId}_{name}.',
            'Open extensions (name-value pairs) offer more flexibility but are not filterable in dynamic rules.',
            $(if($isDateTime){"DateTime data type is supported on schema extensions for Groups."}else{"Data type '$dt' is supported for schema extensions."})
        ) -Template 'SchemaExt') -Force
    } elseif ($ot -in @('Contact','Device','Application','ServicePrincipal')) {
        $row.Recommendation = 'Schema Extension Attribute'
        $row.Justification = "Entra supports schema extensions on $ot."
        $row.Confidence = 'Direct Equivalent'
        $row | Add-Member -NotePropertyName FullRec -NotePropertyValue (New-FullRec -Title "Schema Extension for $ot" -Description $usageDesc -Steps @(
            "1. Register a schema extension targeting the $ot resource type via Graph API.",
            "2. Create extension property '$attrName' with data type '$(if($isDateTime){'DateTime'}else{$dt})'.",
            '3. Populate values via provisioning pipeline or Graph API calls.'
        ) -Details @("Schema extensions on $ot follow standard Graph extension patterns.") -Template 'SchemaExt') -Force
    } else {
        $row.Recommendation = 'External Repository (Cosmos DB / Azure SQL)'
        $row.Justification = "Entra does not support custom object type '$ot'."
        $row.Confidence = 'No Native Equivalent'
        $row | Add-Member -NotePropertyName FullRec -NotePropertyValue (New-FullRec -Title 'External Data Store Required' -Description $usageDesc -Steps @(
            "1. Entra ID does not support custom object type '$ot'. Data must be stored externally.",
            '2. Option A: Azure Cosmos DB for flexible schema, global distribution, and low-latency reads.',
            '3. Option B: Azure SQL Database for relational data with strong consistency.',
            '4. Build a Lifecycle Workflow with a custom task extension (Logic App) to sync data between Entra ID events and the external store.',
            '5. Expose a custom API (Azure API Management) for applications that consumed this data from MIM.'
        ) -Details @(
            'Consider using Managed Identities for secure access between services.',
            'If this object was referenced in MIM policies, the policy logic must be replicated in custom code.',
            'Azure Cosmos DB supports change feed for event-driven sync patterns.'
        ) -Template 'External') -Force
    }
}

# --- MPR-centric v3.2 helpers (Test-EntraFeasibility, Resolve-WorkflowsFromGuidString, Resolve-SetObj, Get-MprTargetObjectKind) ---
# Hard-coded Entra feasibility reference. Each template entry returns:
#   Feasibility = 'Direct'|'Partial'|'Gap'
#   Limitations = string[]
#   Adjustments = string[]
function Test-EntraFeasibility {
    param([string]$TemplateId, [hashtable]$Context)
    $result = @{ Feasibility='Direct'; Limitations=@(); Adjustments=@() }
    switch ($TemplateId) {
        'CSA' {
            $targetType = $Context['TargetObjectType']
            $dataType = $Context['DataType']
            if ($targetType -notin @('Person','User','ServicePrincipal')) {
                $result.Feasibility='Gap'
                $result.Limitations += "Custom Security Attributes are only supported on User and Service Principal objects (not '$targetType')."
                $result.Adjustments += "Use Schema Extension Attribute on '$targetType' via Microsoft Graph instead."
            }
            if ($dataType -match 'DateTime|Date') {
                $result.Feasibility = if ($result.Feasibility -eq 'Gap') { 'Gap' } else { 'Partial' }
                $result.Limitations += "CSA does not support DateTime data type (supports String, Integer, Boolean only)."
                $result.Adjustments += "Store value as ISO 8601 String (e.g., '2024-01-15T00:00:00Z'); handle date comparison in policy/Logic App."
            }
        }
        'SchemaExt' {
            $targetType = $Context['TargetObjectType']
            if ($targetType -notin @('Person','User','Group','Device','Application','ServicePrincipal','Organization','Contact')) {
                $result.Feasibility='Gap'
                $result.Limitations += "Schema Extensions are supported only on User/Group/Device/Application/ServicePrincipal/Organization/Contact (not '$targetType')."
                $result.Adjustments += "Use an external repository (Dataverse / Cosmos DB / Azure SQL)."
            }
        }
        'DynGroup' {
            $targetType = $Context['TargetObjectType']
            if ($targetType -notin @('Person','User','Device')) {
                $result.Feasibility='Partial'
                $result.Limitations += "Dynamic Groups support only User and Device member types (not '$targetType')."
                $result.Adjustments += "For Group-of-Group scenarios, use a Dynamic Administrative Unit instead."
            }
        }
        'DynAU' {
            $targetType = $Context['TargetObjectType']
            if ($targetType -notin @('Person','User','Group')) {
                $result.Feasibility='Partial'
                $result.Limitations += "Dynamic Administrative Units support User or Group only (not '$targetType')."
            }
        }
        'LCW' {
            $targetType = $Context['TargetObjectType']
            $action = $Context['ActionType']
            if ($targetType -notin @('Person','User','')) {
                $result.Feasibility='Gap'
                $result.Limitations += "Lifecycle Workflows operate on User objects only (not '$targetType')."
                $result.Adjustments += "Use Logic App / Power Automate with Graph API to drive lifecycle changes on '$targetType'."
            }
            if ($action -match 'Read') {
                $result.Feasibility='Partial'
                $result.Limitations += "Read-only operations don't map to LCW (LCW is for lifecycle-event-driven changes)."
            }
        }
        'AP-Approval' {
            $stages = [int]($Context['ApprovalStages'])
            if ($stages -gt 2) {
                $result.Feasibility='Partial'
                $result.Limitations += "Access Packages support at most 2 native approval stages (requested: $stages)."
                $result.Adjustments += "Implement stages 3+ via Logic App approval flow chained after the AP stage 2 approval."
            }
            $approvalSubject = $Context['ApprovalSubject']
            if ($approvalSubject -match 'User-CRUD|Group-CRUD|Create User|Delete User|Create Group|Delete Group') {
                $result.Feasibility='Gap'
                $result.Limitations += "Native Access Package approval cannot gate User/Group create or delete operations."
                $result.Adjustments += "Build a Power Automate approval flow + Graph API call that performs the create/delete after approval."
            }
        }
        'AU-ScopedRole' {
            # Always feasible for User/Group within an AU
            $attrLevelGrant = [bool]$Context['AttributeLevelGrant']
            $builtInOnly = [bool]$Context['BuiltInAttributesOnly']
            if ($attrLevelGrant -and $builtInOnly) {
                $result.Feasibility='Partial'
                $result.Limitations += "Entra scoped roles grant entire role permissions (e.g., 'User Administrator') — not per-attribute write."
                $result.Adjustments += "For attribute-level write control on custom attrs use CSA. For built-in attrs, the scoped role is the closest equivalent."
            }
        }
        'MyGroups' {
            $sourceOfAuthority = $Context['GroupSourceOfAuthority']
            if ($sourceOfAuthority -match 'AD|On-Prem') {
                $result.Feasibility='Partial'
                $result.Limitations += "MyGroups self-service requires the group to be cloud-mastered. AD-synced groups must have their Source of Authority flipped to Entra first."
                $result.Adjustments += "Plan SoA flip via Entra Connect cloud-mastering OR migrate the group to a new cloud-only group."
            }
        }
        'ConnectSync' { }   # AD→Entra always feasible
        'CloudSync' { }     # Preferred path; always feasible for AD inbound
        'IPP-API' {
            $sourceKind = $Context['SourceSystemKind']
            if ($sourceKind -match 'AD$') {
                $result.Feasibility='Partial'
                $result.Limitations += "Inbound Provisioning API is for HR/external systems. AD inbound should use Connect Sync or Cloud Sync."
            }
        }
        'EApp-SCIM' {
            $targetHasScim = [bool]$Context['TargetHasSCIM']
            if (-not $targetHasScim -and $Context['TargetSystemKind'] -notmatch 'Gallery|SAP|ServiceNow|Workday|Salesforce|Box|GSuite|Workplace|Slack') {
                $result.Feasibility='Partial'
                $result.Limitations += "Target system has no documented SCIM endpoint / gallery connector. Provisioning will require a Logic App custom SCIM bridge OR ECMA Connector Host."
                $result.Adjustments += "Option A: ECMA Connector Host (on-prem agent + SQL/LDAP/Web Services connector). Option B: Logic App that translates Entra provisioning events to the target API."
            }
        }
        'ECMA' { }
        'CustomSCIM-LogicApp' { $result.Feasibility='Partial' }
        'CA-Policy' { }
        'SSPR' { }
        'CustomObject' {
            $result.Feasibility='Gap'
            $result.Limitations += "Entra ID does not support custom object types beyond User/Group/Device/Application/ServicePrincipal/AU/Organization."
            $result.Adjustments += "Store the data in an external repository (Dataverse for low-code UI; Cosmos DB for flexible schema; Azure SQL for relational data). Build a Power Apps canvas app + Power Automate / Logic App for CRUD + governance."
        }
        'Power-Automate-Approval-UserCRUD' {
            $result.Feasibility='Gap'
            $result.Limitations += "User CRUD (create/delete) is not supported by native Access Package approval workflows."
            $result.Adjustments += "Implement via Power Automate Approvals + Graph API POST/DELETE /users."
        }
        'Retire' { $result.Feasibility='Direct' }
        'Review' { $result.Feasibility='Partial' }
        default { }
    }
    return $result
}

# Resolve list of WF objects from a pipe-separated GUID string
function Resolve-WorkflowsFromGuidString {
    param([string]$GuidString)
    $result = @()
    if (-not $GuidString) { return $result }
    foreach ($g in ($GuidString -split '\|')) {
        $g = ($g.Trim() -replace 'urn:uuid:','')
        if (-not $g) { continue }
        $wf = $customWfs | Where-Object { $_.ObjectGuid -eq $g } | Select-Object -First 1
        if (-not $wf) { $wf = $workflows | Where-Object { $_.ObjectGuid -eq $g } | Select-Object -First 1 }
        if ($wf) { $result += $wf } else { $result += [PSCustomObject]@{ DisplayName="(unresolved WF $($g.Substring(0,[Math]::Min(8,$g.Length))))"; ObjectGuid=$g; Activities=''; HasSyncRuleScope='No'; SyncRuleRefs=@(); WorkflowType='Unknown' } }
    }
    return $result
}

# Resolve a Set by GUID string (returns custom Set if available, otherwise a stub with the resolved name)
function Resolve-SetObj {
    param([string]$GuidString)
    if (-not $GuidString) { return $null }
    $g = ($GuidString.Trim() -replace 'urn:uuid:','')
    if (-not $g) { return $null }
    $s = $customSets | Where-Object { $_.ObjectGuid -eq $g } | Select-Object -First 1
    if ($s) { return $s }
    $s = $sets | Where-Object { $_.ObjectGuid -eq $g } | Select-Object -First 1
    if ($s) { return $s }
    $nm = if ($guidToName.ContainsKey($g)) { $guidToName[$g] } else { "(built-in or unknown set: $($g.Substring(0,[Math]::Min(8,$g.Length))))" }
    return [PSCustomObject]@{ DisplayName=$nm; ObjectGuid=$g; MembershipType='Unknown'; Filter=''; ReferencedAttributes=''; ComponentId="set-$g" }
}

# Compute a per-MPR "kind" useful for pattern classification (target object type heuristic)
function Get-MprTargetObjectKind {
    param($MprAnalysis)
    $candidates = @()
    foreach ($setCtx in @($MprAnalysis.ResourceCurrentSetObj, $MprAnalysis.ResourceFinalSetObj)) {
        if ($setCtx -and $setCtx.Filter) {
            $f = [System.Web.HttpUtility]::HtmlDecode($setCtx.Filter)
            if ($f -match '/(Person|User|Group|Contact|Device|Application|ServicePrincipal|ma-data|SynchronizationRule|WorkflowDefinition|Set|ManagementPolicyRule)\b') { $candidates += $Matches[1] }
        }
        if ($setCtx -and $setCtx.DisplayName -match '\b(Person|User|Group|Contractor|Employee|Account)\b') { $candidates += $Matches[1] }
    }
    if ($candidates.Count -eq 0) { return 'Person' }   # default
    # Normalize Person/User -> Person
    $c = $candidates[0]
    if ($c -match 'Contractor|Employee|Account') { return 'Person' }
    return $c
}

# --- Pattern classifier + narrative builder ---

# Pattern classifier — returns ordered list of pattern IDs (handles hybrids)
function Get-MprPatterns {
    param($Mpr, $RelWfs)
    if ($Mpr.Disabled -match 'True') { return @('P0') }
    $patterns = @()

    # Authentication gate
    if ($Mpr.AuthenticationWorkflows) {
        $isPwdContext = ($Mpr.ActionParameters -match 'Password|Credential' -or $Mpr.DisplayName -match 'Password|Credential|Reset|Registration')
        if ($isPwdContext) { $patterns += 'P6a' } else { $patterns += 'P6b' }
    }
    # Authorization (approval)
    if ($Mpr.AuthorizationWorkflows) { $patterns += 'P5' }

    # Action workflow patterns
    if ($Mpr.ActionWorkflows) {
        $allActivities = @()
        $anyHasSr = $false
        foreach ($wf in $RelWfs.Action) {
            if ($wf.Activities) { $allActivities += ($wf.Activities -split ',\s*') }
            if ($wf.HasSyncRuleScope -eq 'Yes') { $anyHasSr = $true }
        }
        $allActivities = $allActivities | Where-Object { $_ } | Select-Object -Unique
        if ($anyHasSr) {
            $patterns += 'P2'
        } elseif ($allActivities.Count -eq 1 -and $allActivities -contains 'SendEmailNotification') {
            # P3a (request-driven email) vs P3b (lifecycle-driven email)
            if ($Mpr.ActionType -match 'Create|Add|Delete|Remove') { $patterns += 'P3b' } else { $patterns += 'P3a' }
        } elseif ($allActivities.Count -gt 0) {
            $patterns += 'P3'
        }
    }

    # Set transition
    if ($Mpr.MPRType -eq 'SetTransition') {
        $patterns += 'P7'
    }

    # Permission grant (only adds a P1 subpattern when no other patterns apply)
    $isGrantOnly = ($Mpr.GrantRight -match 'True') -and (-not $Mpr.ActionWorkflows) -and (-not $Mpr.AuthorizationWorkflows) -and (-not $Mpr.AuthenticationWorkflows) -and ($Mpr.MPRType -eq 'Request')
    if ($isGrantOnly) {
        $params = ($Mpr.ActionParameters -join ' ')
        $dn = $Mpr.DisplayName
        # P1a admin delegation: requestor set name suggests admin/operator scope
        # P1b user self-service: principal set looks self-referential or "Owner"; target attrs are self-editable
        # P1c group owner/membership: target attrs are member|owner; resource set type is Group
        # P1d custom attribute: action params include custom-prefixed attr names
        # P1e service/sync account
        $subpattern = 'P1a'   # default to admin delegation
        if ($dn -match 'Self|Own|Profile' -or $params -match '\bsamAccount|mail|displayName|preferredLanguage|telephoneNumber\b' -and $dn -match 'User') { $subpattern = 'P1b' }
        elseif ($params -match '\b(member|owner|displayedOwner|MembersAddedByUser|MembersRemovedByUser)\b' -or $dn -match 'Group|Membership|Owner') { $subpattern = 'P1c' }
        elseif ($params -match '\b(msc|cust|usr|ext|x|ad|hr)[A-Z]' ) { $subpattern = 'P1d' }
        elseif ($dn -match 'Sync|Service|System|Built-in|MIM' ) { $subpattern = 'P1e' }
        $patterns += $subpattern
    }

    # Request MPR with no grants and no workflows
    if ($Mpr.MPRType -eq 'Request' -and -not $isGrantOnly -and $patterns.Count -eq 0) { $patterns += 'P9' }

    # Always tag P8 if target object type is non-standard
    if ($script:_currentMprTargetKind -and $script:_currentMprTargetKind -notin @('Person','User','Group','Device','Application','ServicePrincipal','Contact')) {
        $patterns += 'P8'
    }

    if ($patterns.Count -eq 0) { $patterns += 'P9' }
    return @($patterns | Select-Object -Unique)
}

# Convert pattern IDs to friendly names
$script:PatternNames = @{
    'P0' = 'Disabled (Retire)'
    'P1a' = 'Permission Grant — Admin Delegation'
    'P1b' = 'Permission Grant — User Self-Service'
    'P1c' = 'Permission Grant — Group Owner / Membership'
    'P1d' = 'Permission Grant — Custom Attributes'
    'P1e' = 'Permission Grant — Service / Sync Account'
    'P2' = 'Provisioning via Sync Rule'
    'P3' = 'Attribute Update via Workflow'
    'P3a' = 'Request-driven Notification'
    'P3b' = 'Lifecycle-driven Notification'
    'P4' = 'Notification Only'
    'P5' = 'Approval / Authorization'
    'P6a' = 'Authentication Gate — Password / Credential'
    'P6b' = 'Authentication Gate — Generic'
    'P7' = 'Set Transition'
    'P8' = 'Custom Object CRUD'
    'P9' = 'Manual Review / Likely Retire'
}

# Build a resolved narrative paragraph describing what this MPR + its components do today in MIM
function Build-MprNarrative {
    param($A)   # MprAnalysis
    $m = $A.Mpr
    $sb = [System.Text.StringBuilder]::new()

    # Sentence 1 — actors + target + action
    $principalDesc = if ($A.PrincipalSetObj) { "members of the '$($A.PrincipalSetObj.DisplayName)' set" + $(if($A.PrincipalSetObj.Filter){" (filter: $((($A.PrincipalSetObj.Filter -replace '<[^>]+>','').Trim()).Substring(0,[Math]::Min(140,($A.PrincipalSetObj.Filter -replace '<[^>]+>','').Trim().Length)))…)"}else{''}) } else { "any requestor" }
    $resourceDesc = if ($A.ResourceCurrentSetObj) { "resources matching '$($A.ResourceCurrentSetObj.DisplayName)'" + $(if($A.ResourceCurrentSetObj.Filter){" (filter: $((($A.ResourceCurrentSetObj.Filter -replace '<[^>]+>','').Trim()).Substring(0,[Math]::Min(140,($A.ResourceCurrentSetObj.Filter -replace '<[^>]+>','').Trim().Length)))…)"}else{''}) } else { "any resource" }
    $actionVerb = switch -Regex ($m.ActionType) {
        'Create' { 'create' }; 'Modify' { 'modify' }; 'Delete' { 'delete' }; 'Read' { 'read' }
        'Add' { 'add' }; 'Remove' { 'remove' }; '\*' { 'perform any operation on' }
        default { "$($m.ActionType.ToLower())" }
    }
    [void]$sb.Append("When $principalDesc submit a request to $actionVerb $resourceDesc, MIM evaluates this Management Policy Rule. ")

    # Sentence 2 — grant
    if ($m.GrantRight -match 'True') {
        if ($m.ActionParameters) {
            [void]$sb.Append("Because GrantRight is true on attributes [$($m.ActionParameters -replace '\|',', ')], the requestor is permitted to set these values. ")
        } else {
            [void]$sb.Append("Because GrantRight is true, the requestor is permitted to perform the operation. ")
        }
    } elseif ($m.MPRType -eq 'Request') {
        [void]$sb.Append("This rule does not itself grant the permission — it gates an already-permitted request through workflows. ")
    }

    # Sentence 3 — AuthN gate
    if ($A.RelWfs.AuthN.Count -gt 0) {
        $names = ($A.RelWfs.AuthN | ForEach-Object { "'$($_.DisplayName)'" }) -join ', '
        [void]$sb.Append("Before the request proceeds, MIM challenges the requestor with the authentication workflow $names (e.g., security questions, OTP, or password re-prompt). ")
    }

    # Sentence 4 — AuthZ approval
    if ($A.RelWfs.AuthZ.Count -gt 0) {
        $names = ($A.RelWfs.AuthZ | ForEach-Object { "'$($_.DisplayName)'" }) -join ', '
        [void]$sb.Append("The request requires approval through workflow(s) $names; approvers (typically the manager or a designated group) must accept before the action runs. ")
    }

    # Sentence 5 — Action WF chain
    if ($A.RelWfs.Action.Count -gt 0) {
        $wfNames = ($A.RelWfs.Action | ForEach-Object { "'$($_.DisplayName)'" }) -join ', '
        [void]$sb.Append("Upon successful authorization MIM executes action workflow(s) $wfNames. ")
        $allActs = @()
        foreach ($w in $A.RelWfs.Action) { if ($w.Activities) { $allActs += ($w.Activities -split ',\s*') } }
        $allActs = $allActs | Where-Object { $_ } | Select-Object -Unique
        if ($allActs.Count -gt 0) {
            $actDescriptions = @()
            foreach ($a in $allActs) {
                switch ($a) {
                    'GenerateUniqueValue' { $actDescriptions += "generates a unique value (e.g., account name) from inputs" }
                    'UpdateResources' { $actDescriptions += "writes attribute values back to the target object" }
                    'CreateResource' { $actDescriptions += "creates a new resource" }
                    'DeleteResources' { $actDescriptions += "deletes the target resource" }
                    'SendEmailNotification' { $actDescriptions += "sends an email notification" }
                    'RunPowerShellScript' { $actDescriptions += "executes an embedded PowerShell script" }
                    'AddToSyncRuleScope' { $actDescriptions += "adds the user to a Synchronization Rule scope, which triggers provisioning to the connected system" }
                    'RequestApproval' { $actDescriptions += "requests approval" }
                    'FunctionActivity' { $actDescriptions += "evaluates a MIMWAL function expression" }
                    default { $actDescriptions += "performs '$a'" }
                }
            }
            [void]$sb.Append("These workflows " + ($actDescriptions -join '; then ') + ". ")
        }
    }

    # Sentence 6 — SR provisioning detail
    if ($A.RelSyncRules.Count -gt 0) {
        foreach ($sr in $A.RelSyncRules) {
            $flowCount = if ($sr.FlowRuleCount) { $sr.FlowRuleCount } else { 0 }
            $sysName = if ($sr.ConnectedSystemName) { $sr.ConnectedSystemName } else { $sr.ConnectedSystem }
            $dirLabel = if ($sr.DirectionLabel) { $sr.DirectionLabel } elseif ($sr.Direction -eq '0') { 'Inbound' } elseif ($sr.Direction -eq '1') { 'Outbound' } else { 'Bidirectional' }
            [void]$sb.Append("Sync Rule '$($sr.DisplayName)' then provisions the user $($dirLabel.ToLower()) to '$sysName' as object type '$($sr.ConnectedObjectType)' with $flowCount attribute flow mapping(s). ")
        }
    }

    return $sb.ToString().Trim()
}


# --- MPR recommendation composer ---

# ---------- 6.B — MPR Recommendation Composer ----------

function New-MprRecommendation {
    param($A)   # MprAnalysis with .Mpr, .Patterns, .RelWfs, .RelSyncRules, .PrincipalSetObj, .ResourceCurrentSetObj, .Narrative, .TargetObjectKind
    $m = $A.Mpr
    $primary = $A.Patterns[0]
    $patternName = $script:PatternNames[$primary]
    $patternsLabel = ($A.Patterns | ForEach-Object { $script:PatternNames[$_] }) -join ' + '

    $resName = if ($A.ResourceCurrentSetObj) { $A.ResourceCurrentSetObj.DisplayName } else { '(unknown resource scope)' }
    $prinName = if ($A.PrincipalSetObj) { $A.PrincipalSetObj.DisplayName } else { '(any requestor)' }
    $resFilter = if ($A.ResourceCurrentSetObj -and $A.ResourceCurrentSetObj.Filter) { ($A.ResourceCurrentSetObj.Filter -replace '<[^>]+>','').Trim() } else { '' }
    $prinFilter = if ($A.PrincipalSetObj -and $A.PrincipalSetObj.Filter) { ($A.PrincipalSetObj.Filter -replace '<[^>]+>','').Trim() } else { '' }
    $resFilterShort = if ($resFilter) { $resFilter.Substring(0,[Math]::Min(160,$resFilter.Length)) } else { '' }
    $prinFilterShort = if ($prinFilter) { $prinFilter.Substring(0,[Math]::Min(160,$prinFilter.Length)) } else { '' }

    $shortRec = ''; $shortJust = ''; $fullRec = $null; $feas = $null

    switch -Regex ($primary) {
        '^P0$' {
            $shortRec = 'Retire (MPR disabled)'
            $shortJust = 'MPR is disabled — no Entra equivalent required.'
            $feas = Test-EntraFeasibility -TemplateId 'Retire' -Context @{}
            $fullRec = New-FullRec -Title 'Retire Disabled MPR' -Description $A.Narrative -Template 'Retire' -Steps @(
                "1. The MPR '$($m.DisplayName)' is disabled in MIM. Confirm with stakeholders that the policy is intentionally inactive and no scheduled re-enable is planned.",
                "2. Document the original purpose (Action: $($m.ActionType); Resource scope: '$resName'; Principal scope: '$prinName') in your decommission log.",
                "3. Do NOT migrate this MPR to Entra. Remove from MIM configuration during decommission."
            ) -Details @("Action: $($m.ActionType). Granted attributes (if any): $($m.ActionParameters).") -Limitations @()
            return @{ Short=$shortRec; Just=$shortJust; Conf='N/A'; FullRec=$fullRec; Feasibility=$feas }
        }

        '^P1a$' {
            $shortRec = "Administrative Unit + scoped role (delegation)"
            $shortJust = "Permission-grant MPR with no workflows. Resource scope '$resName' → AU; principal scope '$prinName' → role assignees."
            $feas = Test-EntraFeasibility -TemplateId 'AU-ScopedRole' -Context @{ TargetObjectType=$A.TargetObjectKind; AttributeLevelGrant=[bool]$m.ActionParameters; BuiltInAttributesOnly=$true }
            $fullRec = New-FullRec -Title 'Administrative Unit + Scoped Role' -Description $A.Narrative -Template 'AU-ScopedRole' -Steps @(
                "1. CREATE ADMINISTRATIVE UNIT in Entra ID > Roles & admins > Administrative units. Name suggestion: 'AU-$resName'.",
                $(if ($A.ResourceCurrentSetObj -and $A.ResourceCurrentSetObj.MembershipType -eq 'Criteria-based') { "2. Use DYNAMIC membership. Translate the Set XPath '$resFilterShort' to an Entra rule (e.g., user.department -eq 'HR' or user.extensionAttribute1 -eq 'Value')." } else { "2. Use ASSIGNED membership. Add the same users/groups that match the MIM Set '$resName'." }),
                "3. ASSIGN scoped role at this AU scope:",
                "   - Role: $(if($A.TargetObjectKind -eq 'Group'){'Groups Administrator'}else{'User Administrator'}) (or a more restrictive role such as 'Helpdesk Administrator' if only password reset is required).",
                "   - Assignees: members of the principal scope ('$prinName'$(if($prinFilterShort){" — filter: $prinFilterShort"}else{''})). Create a Security Group containing these members and assign the role to that group.",
                $(if ($m.ActionParameters) { "4. ATTRIBUTE PERMISSIONS — MIM granted [$($m.ActionParameters -replace '\|',', ')]. The scoped role grants those write permissions for built-in Entra attributes. For attributes NOT covered by the role, use Custom Security Attributes (see P1d pattern)." } else { "4. The role provides full attribute write within the AU scope; no per-attribute restriction is needed." })
            ) -Details @(
                "Principal Set: '$prinName' (filter: $prinFilter).",
                "Resource Set: '$resName' (filter: $resFilter).",
                "Granted attributes: $($m.ActionParameters). Action: $($m.ActionType)."
            ) -Limitations $feas.Limitations
        }

        '^P1b$' {
            $shortRec = 'Entra User Settings (self-service) + Authenticator profile editing'
            $shortJust = "Self-service grant on user's own profile. Use Entra User Settings policy + Entra ID profile editing."
            $feas = Test-EntraFeasibility -TemplateId 'AU-ScopedRole' -Context @{ AttributeLevelGrant=$true; BuiltInAttributesOnly=$true }
            $feas.Limitations += "Entra User Settings policy controls only a fixed subset of properties (e.g., name, phone, photo). For other attributes a custom Power App is required."
            $fullRec = New-FullRec -Title 'Self-Service Profile Editing' -Description $A.Narrative -Template 'SelfService' -Steps @(
                "1. The MPR '$($m.DisplayName)' lets users edit their own attributes [$($m.ActionParameters)]. In Entra, self-service editing is configured tenant-wide.",
                "2. ENTRA SETTINGS: Entra admin center > Users > User settings > 'Users can ... (manage their profile photo, phone, etc.)' — toggle on the supported properties.",
                "3. For attributes NOT covered by built-in self-service (e.g., custom or department-restricted attrs):",
                "   - Build a Power Apps canvas app with a 'My Profile' form bound to the user's record via Graph API.",
                "   - Use a Power Automate flow with the user's delegated context to PATCH /me with the form values.",
                "4. SCOPING: The MIM principal '$prinName' (filter: $prinFilterShort) determines who is granted. In Entra, the Power App can be assigned to a security group with the same membership."
            ) -Details @("Granted attributes: $($m.ActionParameters).", "Filter on principal: $prinFilter") -Limitations $feas.Limitations
        }

        '^P1c$' {
            $shortRec = "MyGroups self-service + Group Owners (cloud-mastered groups)"
            $shortJust = "Permission to manage group ownership/membership. Map to MyGroups + Group Owners policy."
            $feas = Test-EntraFeasibility -TemplateId 'MyGroups' -Context @{ GroupSourceOfAuthority='Cloud' }
            $fullRec = New-FullRec -Title 'MyGroups Self-Service Group Management' -Description $A.Narrative -Template 'MyGroups' -Steps @(
                "1. The MPR '$($m.DisplayName)' lets '$prinName' manage group $($m.ActionParameters) on '$resName'.",
                "2. SET GROUP OWNERS: For each group in scope, set the owner to the principal user/group from MIM. In Entra, owners can natively add/remove members and modify owned-group attributes.",
                "3. ENABLE MyGroups: Entra admin > Groups > General > Self-service group management > 'Owners can manage group membership requests in the Access panel' = Yes.",
                "4. IF the group's source of authority is on-premises AD: PLAN a Source-of-Authority flip (or create a new cloud-only group) before enabling self-service; AD-mastered groups cannot be edited from Entra.",
                "5. For dynamic group membership: convert to Entra Dynamic Groups using user attributes (set rules based on the same MIM criteria)."
            ) -Details @("Granted: $($m.ActionParameters). Resource scope: $resName.") -Limitations $feas.Limitations
        }

        '^P1d$' {
            $shortRec = 'Custom Security Attributes + Attribute Assignment Administrator (scoped)'
            $shortJust = "Permission-grant on custom attribute. Use CSA with scoped attribute assignment role."
            $feas = Test-EntraFeasibility -TemplateId 'CSA' -Context @{ TargetObjectType=$A.TargetObjectKind; DataType='String' }
            $fullRec = New-FullRec -Title 'Custom Security Attributes (RBAC)' -Description $A.Narrative -Template 'CSA' -Steps @(
                "1. The MPR '$($m.DisplayName)' allows '$prinName' to set custom attributes [$($m.ActionParameters)] on '$resName'.",
                "2. CREATE ATTRIBUTE SET: Entra admin > Custom security attributes > Add an attribute set (group attributes by domain, e.g., 'HR-Custom').",
                "3. ADD each MIM attribute [$($m.ActionParameters -replace '\|',', ')] as a CSA attribute (data type: String / Integer / Boolean). For DateTime values, store as ISO 8601 String.",
                "4. ASSIGN 'Attribute Assignment Administrator' role at the ATTRIBUTE SET scope to the principal users/group ('$prinName'). They can then read/write only those attributes.",
                "5. SET VALUES: Via Graph API (PATCH /users/{id} with customSecurityAttributes payload) or via the Entra portal user blade."
            ) -Details @(
                "Principal Set: '$prinName'. Granted attrs: $($m.ActionParameters).",
                "CSA limits: max 500 sets × 500 attrs; supported on User and Service Principal only; data types String/Integer/Boolean."
            ) -Limitations $feas.Limitations
        }

        '^P1e$' {
            $shortRec = 'App permissions for service principals / retire with MIM'
            $shortJust = "Permission grant on service/system account. Map to app permissions or retire with MIM."
            $feas = @{ Feasibility='Partial'; Limitations=@("Service-account style MPRs often don't have a clean Entra equivalent — most are internal to MIM Sync."); Adjustments=@() }
            $fullRec = New-FullRec -Title 'Service / Sync Account Permissions' -Description $A.Narrative -Template 'ServiceAccount' -Steps @(
                "1. The MPR '$($m.DisplayName)' grants service-account style permissions ([$($m.ActionParameters)]) used internally by MIM (sync engine, MA service account, etc.).",
                "2. Most of these permissions become unnecessary when MIM is decommissioned. Verify:",
                "   - Is this permission still needed AFTER MIM is gone? (likely no)",
                "3. If a downstream integration still needs equivalent permissions in Entra, grant the equivalent via app permissions (Graph API role) to a service principal.",
                "4. Document and retire."
            ) -Details @("Principal: $prinName. Granted: $($m.ActionParameters).") -Limitations $feas.Limitations
        }

        '^P2$' {
            # Provisioning via Sync Rule — recommend LCW + Access Package OR Enterprise App provisioning
            $srSummaries = @()
            foreach ($sr in $A.RelSyncRules) {
                $sysName = if ($sr.ConnectedSystemName) { $sr.ConnectedSystemName } else { $sr.ConnectedSystem }
                $dir = if ($sr.DirectionLabel) { $sr.DirectionLabel } else { $sr.Direction }
                $srSummaries += "'$($sr.DisplayName)' → $dir to '$sysName' ($($sr.ConnectedObjectType))"
            }
            $srSummary = if ($srSummaries.Count -gt 0) { $srSummaries -join '; ' } else { '(no SR resolved from workflow XOML)' }
            $sysName0 = if ($A.RelSyncRules.Count -gt 0 -and $A.RelSyncRules[0].ConnectedSystemName) { $A.RelSyncRules[0].ConnectedSystemName } else { 'the target system' }
            $lcwTemplate = switch -Regex ($m.ActionType) { 'Create|Add' { 'Joiner' } 'Delete|Remove' { 'Leaver' } default { 'Mover' } }
            $shortRec = "Lifecycle Workflow ($lcwTemplate) + Access Package for '$sysName0'"
            $shortJust = "Action WF adds Sync Rule to scope → provisioning to '$sysName0'. Map to LCW $lcwTemplate + Access Package assignment."
            $feas = Test-EntraFeasibility -TemplateId 'LCW' -Context @{ TargetObjectType=$A.TargetObjectKind; ActionType=$m.ActionType }
            $fullRec = New-FullRec -Title "Lifecycle Workflow ($lcwTemplate) + Access Package — provisioning to $sysName0" -Description $A.Narrative -Template 'LCW-AP' -Steps @(
                "1. CURRENT BEHAVIOR: When '$prinName' submits a $($m.ActionType) request on '$resName', the Action WF $(($A.RelWfs.Action | ForEach-Object { "'$($_.DisplayName)'" }) -join ', ') adds Sync Rule(s) ($srSummary) to scope, triggering provisioning.",
                "2. CREATE ACCESS PACKAGE in Entra ID Governance > Entitlement Management > Access packages:",
                "   - Name: 'AP-Provision-$sysName0'.",
                "   - Resource roles: the application or group representing '$sysName0' (e.g., the Enterprise App for the target SaaS, or the Security Group used as access scope).",
                "3. CREATE LIFECYCLE WORKFLOW ($lcwTemplate template):",
                "   - Trigger: $(if($lcwTemplate -eq 'Joiner'){'employeeHireDate (Joiner)'}elseif($lcwTemplate -eq 'Leaver'){'employeeLeaveDateTime (Leaver)'}else{'Attribute change (Mover) — scope-in/scope-out on the attribute that drives Set membership'}).",
                "   - Execution condition: $(if($resFilterShort){"translate '$resFilterShort' to LCW scope expression (e.g., user.department -eq 'HR')"}else{"scope to users matching '$resName'"}).",
                "   - Task: 'Request user access package assignment' → select the Access Package created in step 2.",
                "4. ATTRIBUTE FLOW MIGRATION: For each Sync Rule in scope, migrate its attribute mappings to the target Enterprise App's provisioning configuration (Direct mappings for 1:1, Expression mappings for MIMWAL functions). See the linked Sync Rule's detail panel for the full flow table.",
                "5. ACCESS PACKAGE AUTO-ASSIGNMENT POLICY: Configure auto-assignment with a dynamic rule matching the MIM Set criteria so eligible users automatically get the AP without manual request.",
                "6. ADDITIONAL TASKS (LCW): Generate TAP (Joiner), send welcome email, add to security groups, enable account."
            ) -Details @(
                "Sync Rule details: $srSummary.",
                "Resource Set: '$resName' (filter: $resFilter).",
                "Principal Set: '$prinName' (filter: $prinFilter).",
                "LCW template chosen based on MPR Action: $($m.ActionType) → $lcwTemplate."
            ) -Limitations $feas.Limitations
        }

        '^P3$|^P3a$|^P3b$' {
            $allActs = @()
            foreach ($w in $A.RelWfs.Action) { if ($w.Activities) { $allActs += ($w.Activities -split ',\s*') } }
            $allActs = $allActs | Where-Object { $_ } | Select-Object -Unique
            $actsSummary = $allActs -join ', '
            $lcwTemplate = switch -Regex ($m.ActionType) { 'Create|Add' { 'Joiner' } 'Delete|Remove' { 'Leaver' } default { 'Mover' } }
            $shortRec = "Lifecycle Workflow ($lcwTemplate) with custom task extensions for: $actsSummary"
            $shortJust = "Action WF runs $actsSummary on '$resName'. Replace with LCW + Logic App custom task extensions."
            $feas = Test-EntraFeasibility -TemplateId 'LCW' -Context @{ TargetObjectType=$A.TargetObjectKind; ActionType=$m.ActionType }
            $actMappings = @()
            foreach ($a in $allActs) {
                switch ($a) {
                    'UpdateResources' { $actMappings += "'UpdateResources' → LCW custom task extension (Logic App that calls Graph API PATCH /users/{id} with the same attribute writes; attributes affected: [$($m.ActionParameters)])." }
                    'CreateResource' { $actMappings += "'CreateResource' → LCW built-in 'Add user to group' task OR custom task extension that POSTs to /users via Graph." }
                    'DeleteResources' { $actMappings += "'DeleteResources' → LCW built-in 'Delete user' task OR custom task extension DELETE /users/{id}." }
                    'GenerateUniqueValue' { $actMappings += "'GenerateUniqueValue' → use Inbound Provisioning expression SelectUniqueValue(...) at provisioning time; OR generate in Logic App with a uniqueness check loop." }
                    'SendEmailNotification' { $actMappings += "'SendEmailNotification' → LCW built-in 'Send email' task (templated subject/body) OR Logic App with Office 365 Outlook connector for rich HTML." }
                    'RunPowerShellScript' { $actMappings += "'RunPowerShellScript' → Azure Automation Runbook called by a Logic App custom task extension. The PS script's detected commands inform the rewrite target (Graph for Entra, Exchange Online cmdlets for mailbox actions, etc.)." }
                    'FunctionActivity' { $actMappings += "'FunctionActivity' (MIMWAL) → Logic App custom task extension implementing the equivalent expression logic." }
                    'RequestApproval' { $actMappings += "'RequestApproval' → Access Package approval policy (separate from LCW)." }
                    default { $actMappings += "'$a' → manual review; map to LCW custom task extension (Logic App)." }
                }
            }
            $fullRec = New-FullRec -Title "Lifecycle Workflow ($lcwTemplate) with custom task extensions" -Description $A.Narrative -Template 'LCW' -Steps (@(
                "1. CURRENT BEHAVIOR: When '$prinName' requests $($m.ActionType) on '$resName', the Action WF runs activities [$actsSummary] that write back attribute values, create resources, send notifications, etc.",
                "2. CREATE LIFECYCLE WORKFLOW ($lcwTemplate):",
                "   - Trigger: $(switch -Regex ($m.ActionType) { 'Create|Add' { 'employeeHireDate (Joiner)' } 'Delete|Remove' { 'employeeLeaveDateTime (Leaver)' } default { 'Attribute change — Mover (use scope-in/scope-out based on the attribute that drives Set membership)' } }).",
                "   - Execution condition: $(if($resFilterShort){"translate Set filter '$resFilterShort' to user.* expression"}else{"scope to users matching '$resName'"}).",
                "3. MAP EACH MIM WF ACTIVITY TO AN LCW TASK:"
            ) + ($actMappings | ForEach-Object { "   - $_" }) + @(
                "4. CUSTOM TASK EXTENSIONS: For each non-built-in activity, create a Logic App with an HTTP trigger that accepts the LCW callback payload, runs the business logic, and returns an HTTP 200. Register the Logic App as a custom task extension under Lifecycle Workflows > Custom task extensions.",
                "5. TEST CHAIN: Trigger the LCW manually on a test user matching the scope; verify each task completes and the same end state is reached as in MIM."
            )) -Details @(
                "Workflow activities: $actsSummary.",
                "Resource Set filter: $resFilter.",
                "Granted/affected attrs: $($m.ActionParameters)."
            ) -Limitations $feas.Limitations
        }

        '^P4$' {
            $shortRec = 'LCW built-in "Send email" task'
            $shortJust = 'Action WF only sends notification. Map to LCW email task or Logic App.'
            $feas = Test-EntraFeasibility -TemplateId 'LCW' -Context @{ TargetObjectType=$A.TargetObjectKind; ActionType=$m.ActionType }
            $fullRec = New-FullRec -Title 'LCW Email Notification' -Description $A.Narrative -Template 'LCW-Email' -Steps @(
                "1. The MPR triggers a notification-only workflow.",
                "2. In LCW: add 'Send email' task; populate recipient (user, manager, or fixed group) and subject/body from the MIM WF email template.",
                "3. For rich HTML / branded templates: use a Logic App custom task extension with the Office 365 Outlook 'Send an email (V2)' action.",
                "4. SCOPE: $(if($resFilterShort){"LCW execution condition $resFilterShort"}else{"users matching '$resName'"})."
            ) -Details @("Action: $($m.ActionType). Resource: '$resName'.") -Limitations $feas.Limitations
        }

        '^P5$' {
            $authzNames = ($A.RelWfs.AuthZ | ForEach-Object { "'$($_.DisplayName)'" }) -join ', '
            $stages = if ($A.RelWfs.AuthZ.Count -gt 0) { $A.RelWfs.AuthZ.Count } else { 1 }
            $approvalSubject = "$($m.ActionType) on $($A.TargetObjectKind)"
            $shortRec = "Access Package approval policy ($stages stage(s)) — approvers from $authzNames"
            $shortJust = "Authorization WF gates the request with approval. Map to Access Package approval stages."
            $feas = Test-EntraFeasibility -TemplateId 'AP-Approval' -Context @{ ApprovalStages=$stages; ApprovalSubject=$approvalSubject }
            $fullRec = New-FullRec -Title 'Access Package with Approval Policy' -Description $A.Narrative -Template 'AP-Approval' -Steps @(
                "1. CURRENT BEHAVIOR: When '$prinName' requests $($m.ActionType) on '$resName', MIM triggers the authorization workflow(s) $authzNames which collect approvals before the action proceeds.",
                "2. CREATE ACCESS PACKAGE in Entra ID Governance > Entitlement Management > Access packages:",
                "   - Resource roles: groups/apps/SP sites representing '$resName' (e.g., a Security Group whose membership grants the target access).",
                "3. CREATE ASSIGNMENT POLICY with approval:",
                "   - Stage 1 approver: $(if($authzNames -match 'Manager'){'Requestor''s manager'}elseif($authzNames -match 'Owner'){'Resource owner'}else{'Specific users/group from ' + $authzNames})",
                $(if ($stages -ge 2) { "   - Stage 2 approver: $(if($authzNames -match 'IT|Security'){'IT or Security team group'}else{'Secondary approver group (define based on AuthZ WF logic)'})." } else { "   - Single-stage approval." }),
                "   - Justification required: Yes (mirrors MIM 'reason' field).",
                "   - Expiration: Set to match MIM request timeout (default 14 days).",
                "4. REQUESTOR SCOPE: Map MIM principal '$prinName'$(if($prinFilterShort){" (filter: $prinFilterShort)"}else{''}) to AP requestor 'Specific users and groups' policy.",
                "5. ENABLE ACCESS REVIEWS (quarterly recommended) for periodic validation."
            ) -Details @(
                "Authorization workflow(s): $authzNames.",
                "Resource Set: '$resName' ($resFilter).",
                "Principal Set: '$prinName' ($prinFilter)."
            ) -Limitations $feas.Limitations
        }

        '^P6[ab]$' {
            $authnNames = ($A.RelWfs.AuthN | ForEach-Object { "'$($_.DisplayName)'" }) -join ', '
            if ($primary -eq 'P6a') {
                $shortRec = 'SSPR + Authentication Methods policy + TAP (for password/credential gate)'
                $shortJust = "AuthN WF guards password/credential operation. Map to SSPR + Auth Methods."
                $feas = Test-EntraFeasibility -TemplateId 'SSPR' -Context @{}
                $fullRec = New-FullRec -Title 'SSPR + Authentication Methods Policy' -Description $A.Narrative -Template 'SSPR' -Steps @(
                    "1. The MPR challenges users in '$prinName' with $authnNames before $($m.ActionType) on '$resName' (password/credential context).",
                    "2. ENABLE SSPR: Entra admin > Protection > Password reset. Configure registration, notifications, and required authentication methods.",
                    "3. AUTHENTICATION METHODS POLICY: Entra > Protection > Authentication methods. Enable Microsoft Authenticator, FIDO2, OATH, etc. matching the MIM gate strength.",
                    "4. For initial credential provisioning use TAP (Temporary Access Pass): Auth methods > TAP. Add 'Generate TAP' to the Joiner LCW.",
                    "5. SCOPE: Target '$prinName' via the SSPR policy 'Selected groups' setting."
                ) -Details @("AuthN WF(s): $authnNames.", "Action: $($m.ActionType) on '$resName'.") -Limitations $feas.Limitations
            } else {
                $shortRec = 'Conditional Access + Authentication Strengths'
                $shortJust = "AuthN WF gates a non-password operation. Map to CA with authentication strength."
                $feas = Test-EntraFeasibility -TemplateId 'CA-Policy' -Context @{}
                $fullRec = New-FullRec -Title 'Conditional Access + Authentication Strengths' -Description $A.Narrative -Template 'CA-Policy' -Steps @(
                    "1. The MPR requires authentication challenge $authnNames before '$prinName' can $($m.ActionType) on '$resName'.",
                    "2. CREATE CA POLICY: Entra > Protection > Conditional Access > New policy.",
                    "   - Users: target '$prinName' (Security Group mirroring the MIM principal Set).",
                    "   - Cloud apps: the application(s) representing the target operation.",
                    "   - Conditions: optional location/device filters.",
                    "   - Grant: Require MFA AND Authentication Strength = $(if($authnNames -match 'FIDO|Strong|Phishing'){'Phishing-resistant MFA'}else{'Multi-factor authentication'}).",
                    "3. AUTHENTICATION METHODS POLICY: ensure allowed methods (FIDO2, Microsoft Authenticator, phone) are configured under Protection > Authentication methods.",
                    "4. NAMED LOCATIONS (optional): replace MIM network-based gates."
                ) -Details @("AuthN WF(s): $authnNames.", "Principal scope: $prinFilter.") -Limitations $feas.Limitations
            }
        }

        '^P7$' {
            $hasActionWf = [bool]$m.ActionWorkflows
            if ($hasActionWf) {
                $shortRec = "Dynamic Group + Lifecycle Workflow (event-driven from membership change)"
                $shortJust = "Set Transition with Action WF: replace Set with Dynamic Group; trigger LCW on attribute change."
                $feas = Test-EntraFeasibility -TemplateId 'LCW' -Context @{ TargetObjectType=$A.TargetObjectKind; ActionType=$m.ActionType }
                $fullRec = New-FullRec -Title 'Dynamic Group + Mover LCW' -Description $A.Narrative -Template 'DynGroup-LCW' -Steps @(
                    "1. CURRENT BEHAVIOR: When a user transitions into/out of Set '$resName' (filter: $resFilterShort), the Action WF runs $((($A.RelWfs.Action | ForEach-Object { "'$($_.DisplayName)'" }) -join ', ')).",
                    "2. CREATE DYNAMIC GROUP that mirrors the Set filter: rule = $resFilterShort translated to Entra dynamic group syntax (e.g., (user.department -eq 'HR')).",
                    "3. CREATE LCW (Mover): trigger = attribute change matching the Set's pivot attribute. Use scope-in/scope-out behavior.",
                    "4. Map WF activities to LCW tasks (same as P3 mappings)."
                ) -Details @("Set: '$resName' filter: $resFilter.") -Limitations $feas.Limitations
            } else {
                $shortRec = 'Dynamic Group (no action — pure scope gate)'
                $shortJust = "Set Transition with no Action WF — pure membership-based scope. Map to Dynamic Group."
                $feas = Test-EntraFeasibility -TemplateId 'DynGroup' -Context @{ TargetObjectType=$A.TargetObjectKind }
                $fullRec = New-FullRec -Title 'Dynamic Security Group' -Description $A.Narrative -Template 'DynGroup' -Steps @(
                    "1. CURRENT BEHAVIOR: Set Transition MPR with no action — pure scope gate fired on membership change of '$resName'.",
                    "2. CREATE DYNAMIC SECURITY GROUP mirroring the Set filter: $resFilterShort.",
                    "3. Assign downstream access (groups, apps, role assignments) to this Dynamic Group."
                ) -Details @("Set filter: $resFilter.") -Limitations $feas.Limitations
            }
        }

        '^P8$' {
            $shortRec = 'Custom UI (Power Apps + Dataverse) + Power Automate flows'
            $shortJust = "MPR manages non-standard object type '$($A.TargetObjectKind)' — no Entra equivalent."
            $feas = Test-EntraFeasibility -TemplateId 'CustomObject' -Context @{ TargetObjectType=$A.TargetObjectKind }
            $fullRec = New-FullRec -Title 'Custom Application for non-standard object type' -Description $A.Narrative -Template 'CustomObject' -Steps @(
                "1. The MPR manages '$($A.TargetObjectKind)' — Entra has no native equivalent for this object type.",
                "2. BUILD CUSTOM UI: Power Apps canvas app (or Power Pages portal) with a CRUD form for the custom entity.",
                "3. BACKING STORE: Dataverse (preferred, low-code, includes RBAC) OR Azure SQL / Cosmos DB if you need a specific schema.",
                "4. RBAC: Mirror the MIM permission model in the data store (Dataverse table permissions) or in the Power App (via security groups checked in the OnStart).",
                "5. WORKFLOWS: Replace MIM WF activities with Power Automate flows behind the form.",
                "6. APPROVAL: If approval was required, use Power Automate Approvals (auto-handles email + Teams approval cards)."
            ) -Details @("Target object kind: $($A.TargetObjectKind).") -Limitations $feas.Limitations
        }

        '^P9$' {
            $shortRec = 'Manual review — likely retire'
            $shortJust = 'No grants, no workflows, no clear pattern. Likely legacy or read-only artifact.'
            $feas = Test-EntraFeasibility -TemplateId 'Review' -Context @{}
            $fullRec = New-FullRec -Title 'Manual Review Required' -Description $A.Narrative -Template 'Review' -Steps @(
                "1. The MPR '$($m.DisplayName)' has no GrantRight, no workflows, and no clear MIM pattern. Likely a read-only, legacy, or implicit-permission artifact.",
                "2. Investigate: Open the MPR in the MIM Portal and check Request History for past hits.",
                "3. If unused for 90+ days: retire. If used: file an issue with the specifics and reopen this analysis with the additional context."
            ) -Details @("Action: $($m.ActionType). Principal: '$prinName'. Resource: '$resName'.") -Limitations @()
        }

        default {
            $shortRec = 'Manual review'
            $shortJust = "Unclassified pattern: $primary"
            $feas = Test-EntraFeasibility -TemplateId 'Review' -Context @{}
            $fullRec = New-FullRec -Title 'Unclassified — Manual Review' -Description $A.Narrative -Template 'Review' -Steps @("Investigate the MPR manually.") -Details @()
        }
    }

    # Confidence from feasibility
    $conf = switch ($feas.Feasibility) { 'Direct' { 'Direct Equivalent' } 'Partial' { 'Partial Equivalent' } 'Gap' { 'No Native Equivalent' } default { 'Review' } }
    if ($primary -eq 'P0') { $conf = 'N/A' }

    # If patterns are hybrid, prepend hybrid notice to short rec
    if ($A.Patterns.Count -gt 1) {
        $shortJust = "[Hybrid: $patternsLabel] " + $shortJust
    }

    return @{ Short=$shortRec; Just=$shortJust; Conf=$conf; FullRec=$fullRec; Feasibility=$feas; Patterns=$A.Patterns; PrimaryPattern=$primary; PatternLabel=$patternsLabel }
}


# --- Sync Rule analyzer + composer ---

# ---------- 6.C — Sync Rule analyzer + composer ----------

function Classify-SyncRule {
    param($Sr, [int]$WfRefCount, [int]$MprRefCount)
    if ($WfRefCount -gt 0 -and $MprRefCount -gt 0) { return 'MPR-Triggered' }
    if ($WfRefCount -gt 0) { return 'WF-Triggered' }
    # SR fired by sync engine independent of MPRs
    if (-not $Sr.OutboundIsFilterBased -or $Sr.OutboundIsFilterBased -eq 'False') {
        return 'Baseline-Fabric'
    }
    if ($Sr.OutboundIsFilterBased -eq 'True') {
        return 'Filter-Based-Outbound'
    }
    return 'Unused'
}

function Get-FlowRuleEntraMapping {
    param($Flow, $SrAnalysis)
    # Determine Entra mapping family
    $dir = $SrAnalysis.Sr.DirectionLabel
    $sys = $SrAnalysis.Sr.ConnectedSystemName

    $entraType = 'Direct mapping'
    $entraNote = ''
    if ($Flow.IsExpression -eq $true -or $Flow.IsExpression -eq 'True') {
        $entraType = 'Expression mapping'
        $entraNote = "Translate MIM function `"$($Flow.Expression)`" to Entra expression syntax. Common conversions: IIF→IIF, Left/Mid/Right→Mid, BitAnd/BitOr→BitAnd/BitOr, +(a,b)→Join('',a,b), Trim→Trim, CRLF→ConstAsync(Char(13)+Char(10)). MIMWAL functions have no Entra equivalent — implement in a pre-step Logic App or PowerShell custom extension."
    }
    elseif (-not $Flow.Source -or $Flow.Source -match '^"[^"]*"$' -or $Flow.Source -match '^[0-9]+$') {
        $entraType = 'Constant mapping'
        $entraNote = "Use a Constant value mapping in the Enterprise App provisioning blade with value $($Flow.Source)."
    }

    $isInitial = ($Flow.FlowType -eq 'Initial')
    if ($isInitial) {
        $entraNote += " [INITIAL FLOW] Enable 'Apply this mapping during object creation only' in the Enterprise App provisioning attribute mapping editor."
    }
    if ($Flow.FlowType -eq 'Conditional') {
        $entraNote += " [CONDITIONAL] Move the condition `"$($Flow.Condition)`" into the Enterprise App provisioning Scoping Filter rather than per-attribute condition (Entra has no per-attribute conditional flow)."
    }

    # Inbound vs outbound classification
    $family = ''
    if ($dir -match 'Inbound') {
        if ($sys -match 'AD|ActiveDirectory') {
            $family = 'Entra Connect Sync inbound rule (AD → Entra)'
        } else {
            $family = 'Inbound Provisioning API SCIM attribute mapping (external HR/IDP → Entra)'
        }
    } elseif ($dir -match 'Outbound') {
        if ($sys -match 'AD|ActiveDirectory') {
            $family = 'Entra Connect Sync outbound rule (Entra → AD writeback) — Cloud Sync does not support writeback'
        } elseif ($sys -match 'SCIM|Workday|ServiceNow|Salesforce|SuccessFactors|SAP') {
            $family = "Enterprise App SCIM provisioning attribute mapping ($sys)"
        } else {
            $family = "ECMA Connector Host attribute mapping OR Logic App + custom SCIM endpoint ($sys)"
        }
    } else {
        $family = 'Direction unclear — verify and pick Inbound Provisioning or Outbound Provisioning accordingly.'
    }

    return @{ Family=$family; Type=$entraType; Note=$entraNote }
}

function Build-SyncRuleNarrative {
    param($SrAnalysis)
    $sr = $SrAnalysis.Sr
    $dir = $sr.DirectionLabel
    $sys = if ($sr.ConnectedSystemName) { $sr.ConnectedSystemName } else { $sr.ConnectedSystem }
    $cs = $sr.ConnectedObjectType
    $mv = $sr.MetaverseObjectType
    $createsCs = ($sr.CreatesConnectedSystemObject -eq 'True')
    $createsMv = ($sr.CreatesMetaverseObject -eq 'True')
    $deprov = ($sr.DisconnectsConnectedSystemObject -eq 'True')
    $flowCount = $sr.FlowRuleCount
    $initialCount = (@($sr.FlowRules | Where-Object { $_.FlowType -eq 'Initial' })).Count
    $persistentCount = (@($sr.FlowRules | Where-Object { $_.FlowType -eq 'Persistent' })).Count
    $conditionalCount = (@($sr.FlowRules | Where-Object { $_.FlowType -eq 'Conditional' })).Count

    $verb = if ($dir -match 'Outbound') { 'projects' } else { 'imports' }
    $obj1 = if ($dir -match 'Outbound') { "metaverse '$mv'" } else { "connected '$cs' objects from '$sys'" }
    $obj2 = if ($dir -match 'Outbound') { "as '$cs' objects in connected system '$sys'" } else { "into metaverse '$mv'" }

    $narr = "Sync Rule '$($sr.DisplayName)' $verb $obj1 $obj2. "
    if ($createsCs) { $narr += "It creates new objects in the connected system. " }
    if ($createsMv) { $narr += "It projects new metaverse objects. " }
    if ($deprov) { $narr += "On disconnect/scope-out it deprovisions the connected-system object. " }
    if ($sr.RelationshipCriteria) { $narr += "Join key(s): $($sr.RelationshipCriteria). " }
    if ($sr.ConnectorFilter) { $narr += "Connector filter scope: $($sr.ConnectorFilter). " }
    if ($sr.OutboundScopingFilter) { $narr += "Outbound scoping filter: $($sr.OutboundScopingFilter). " }
    $narr += "Carries $flowCount attribute flow rule(s): $persistentCount persistent, $initialCount initial-only, $conditionalCount conditional. "
    if ($SrAnalysis.TriggeringMprs.Count -gt 0) {
        $names = ($SrAnalysis.TriggeringMprs | Select-Object -First 3 | ForEach-Object { "'$($_.DisplayName)'" }) -join ', '
        $more = if ($SrAnalysis.TriggeringMprs.Count -gt 3) { " and $($SrAnalysis.TriggeringMprs.Count - 3) more" } else { '' }
        $narr += "Triggered by MPR(s): $names$more. "
    } else {
        $narr += "Not triggered by any MPR — runs as part of the baseline sync schedule. "
    }
    return $narr
}

function New-SyncRuleRecommendation {
    param($SrA)
    $sr = $SrA.Sr
    $cat = $SrA.Category
    $dir = $sr.DirectionLabel
    $sys = if ($sr.ConnectedSystemName) { $sr.ConnectedSystemName } else { $sr.ConnectedSystem }

    $shortRec=''; $shortJust=''; $fullRec=$null; $feas=$null
    switch ($cat) {
        'MPR-Triggered' {
            $mprList = ($SrA.TriggeringMprs | Select-Object -First 5 | ForEach-Object { "'$($_.DisplayName)'" }) -join ', '
            $shortRec = "Migrate with parent MPR(s) — see Migration Pattern recommendation"
            $shortJust = "This SR is triggered by MPR(s) [$mprList] via AddToSyncRuleScope. Its provisioning logic and attribute flows migrate together with the parent's LCW + Access Package design."
            $feas = Test-EntraFeasibility -TemplateId 'LCW' -Context @{ TargetObjectType=$sr.MetaverseObjectType }
            $fullRec = New-FullRec -Title 'Migrate with parent MPR(s)' -Description (Build-SyncRuleNarrative -SrAnalysis $SrA) -Template 'SR-MPR-Bound' -Steps @(
                "1. This SR is bound to MPR(s): $mprList. Do NOT migrate it in isolation — follow the parent MPR's full recommendation.",
                "2. The attribute flow table below maps each MIM flow rule to its Entra equivalent (direct mapping, expression, constant, scoping). Apply those mappings in the target Enterprise App provisioning configuration created by the parent MPR's plan.",
                "3. For inbound flows: configure on Entra Connect / Cloud Sync / Inbound Provisioning API as appropriate.",
                "4. For outbound flows: configure on the Enterprise App provisioning blade or via ECMA Connector Host."
            ) -Details @("Connected system: $sys ($($sr.ConnectedObjectType)). Metaverse: $($sr.MetaverseObjectType).") -Limitations $feas.Limitations
        }
        'WF-Triggered' {
            $shortRec = "WF-triggered but no MPR found — verify"
            $shortJust = "Workflow references this SR via AddToSyncRuleScope but no MPR resolves to those workflows. Verify if WF is reachable."
            $feas = @{ Feasibility='Partial'; Limitations=@('Orphaned trigger chain — verify usage before retiring.'); Adjustments=@() }
            $fullRec = New-FullRec -Title 'Unresolved trigger chain — verify' -Description (Build-SyncRuleNarrative -SrAnalysis $SrA) -Template 'SR-Unresolved' -Steps @(
                "1. A workflow references this SR but no enabled MPR triggers that workflow.",
                "2. Confirm with stakeholders if the WF is invoked by other means (out-of-band, scheduled, manually) before deciding to retire.",
                "3. If still required, migrate per the WF's known invocation pattern."
            ) -Details @() -Limitations $feas.Limitations
        }
        'Baseline-Fabric' {
            if ($dir -match 'Outbound' -and $sys -match 'AD|ActiveDirectory') {
                $shortRec = "Entra Connect Sync outbound rule (write-back to AD)"
                $shortJust = "Baseline outbound SR pushing metaverse changes to on-prem AD. Map to Entra Connect outbound rule (Cloud Sync does NOT support writeback)."
                $feas = Test-EntraFeasibility -TemplateId 'ConnectSync' -Context @{}
            }
            elseif ($dir -match 'Outbound') {
                $shortRec = "Enterprise App SCIM provisioning attribute mappings ($sys)"
                $shortJust = "Baseline outbound provisioning to '$sys'. Map to Enterprise App provisioning."
                $feas = Test-EntraFeasibility -TemplateId 'Provisioning' -Context @{}
            }
            elseif ($dir -match 'Inbound' -and $sys -match 'AD|ActiveDirectory') {
                $shortRec = "Entra Connect Sync inbound rule (AD → Entra)"
                $shortJust = "Baseline AD import. Map to Entra Connect Sync inbound rule."
                $feas = Test-EntraFeasibility -TemplateId 'ConnectSync' -Context @{}
            }
            elseif ($dir -match 'Inbound') {
                $shortRec = "Inbound Provisioning API SCIM mapping (from $sys)"
                $shortJust = "Baseline inbound from HR/external. Map to Inbound Provisioning API attribute mappings."
                $feas = Test-EntraFeasibility -TemplateId 'Provisioning' -Context @{}
            }
            else {
                $shortRec = "Baseline sync fabric — review direction and map to Provisioning/Connect"
                $shortJust = "SR runs independent of MPRs."
                $feas = @{ Feasibility='Partial'; Limitations=@(); Adjustments=@() }
            }
            $fullRec = New-FullRec -Title 'Baseline sync fabric migration' -Description (Build-SyncRuleNarrative -SrAnalysis $SrA) -Template 'SR-Baseline' -Steps @(
                "1. This SR runs as part of the baseline sync schedule (not gated by MPRs).",
                "2. TARGET ENTRA CAPABILITY: $shortRec",
                "3. Object scope: '$($sr.ConnectedObjectType)' ↔ '$($sr.MetaverseObjectType)'.",
                "4. Join key(s): $($sr.RelationshipCriteria) — replicate as matching criteria in the Entra connector configuration.",
                $(if ($sr.ConnectorFilter) { "5. Connector filter scope: $($sr.ConnectorFilter) — port to Entra Connect rule scoping or provisioning Scoping Filter." } else { "5. No connector filter; full object scope." }),
                "6. ATTRIBUTE FLOWS: see the flow rule table below; each row carries its Entra-side mapping recommendation."
            ) -Details @("Connected system: $sys.", "Object types: CS=$($sr.ConnectedObjectType), MV=$($sr.MetaverseObjectType).", "Flow rule count: $($sr.FlowRuleCount)") -Limitations $feas.Limitations
        }
        'Filter-Based-Outbound' {
            $shortRec = "Dynamic Group + Enterprise App provisioning scoping"
            $shortJust = "Outbound filter-based SR — membership determined by attribute filter. Map to Dynamic Group used as App assignment scope."
            $feas = Test-EntraFeasibility -TemplateId 'DynGroup' -Context @{ TargetObjectType=$sr.MetaverseObjectType }
            $fullRec = New-FullRec -Title 'Filter-Based Outbound → Dynamic Group + App Provisioning' -Description (Build-SyncRuleNarrative -SrAnalysis $SrA) -Template 'SR-FilterBased' -Steps @(
                "1. This SR uses `msidmOutboundIsFilterBased=True` — membership in the connected system is determined dynamically by an attribute filter.",
                "2. Outbound scoping filter: $($sr.OutboundScopingFilter)",
                "3. CREATE DYNAMIC GROUP in Entra with rule translated from the scoping filter.",
                "4. ASSIGN the corresponding Enterprise App to that Dynamic Group with 'Provision On-Demand' enabled.",
                "5. Configure provisioning attribute mappings from the flow rule table below."
            ) -Details @("Scoping filter: $($sr.OutboundScopingFilter)") -Limitations $feas.Limitations
        }
        default {
            $shortRec = "Unused — candidate for retirement"
            $shortJust = "No MPR or WF references this SR."
            $feas = @{ Feasibility='N/A'; Limitations=@(); Adjustments=@() }
            $fullRec = New-FullRec -Title 'Unused — Retire' -Description (Build-SyncRuleNarrative -SrAnalysis $SrA) -Template 'SR-Unused' -Steps @(
                "1. No MPR or workflow references this SR; verify it isn't run-on-demand before retiring.",
                "2. If unused, omit from migration."
            ) -Details @() -Limitations @()
        }
    }
    $conf = switch ($feas.Feasibility) { 'Direct' { 'Direct Equivalent' } 'Partial' { 'Partial Equivalent' } 'Gap' { 'No Native Equivalent' } 'N/A' { 'N/A' } default { 'Review' } }
    return @{ Short=$shortRec; Just=$shortJust; Conf=$conf; FullRec=$fullRec; Feasibility=$feas; Category=$cat }
}


# --- Apply (build analyses + attach recommendations) ---

# ---------- 6.D — Apply: build analyses and attach recommendations ----------

# Normalize DirectionLabel on SRs (used throughout composers/narratives)
foreach ($sr in $syncRules) {
    if (-not ($sr.PSObject.Properties.Name -contains 'DirectionLabel')) {
        $dl = if ($sr.Direction -eq '0' -or $sr.Direction -eq 'Inbound') { 'Inbound' }
              elseif ($sr.Direction -eq '1' -or $sr.Direction -eq 'Outbound') { 'Outbound' }
              else { 'Bidirectional' }
        $sr | Add-Member -NotePropertyName DirectionLabel -NotePropertyValue $dl -Force
    }
}

# Build relationship maps NOW (Phase 6) so MPR analysis can use them
$wfGuidToMprs = @{}
$setGuidToMprs = @{}
$srNameToMprs = @{}    # SR display name -> MPRs that ultimately reference it via WF
$srNameToWfs  = @{}    # SR display name -> WFs that reference it
$srGuidToMprs = @{}
$srGuidToWfs  = @{}

foreach ($m in $customMprs) {
    $wfGuids = @()
    if ($m.ActionWorkflows)         { $wfGuids += $m.ActionWorkflows -split '\|' | ForEach-Object { ($_.Trim()) -replace 'urn:uuid:','' } | Where-Object { $_ } }
    if ($m.AuthorizationWorkflows)  { $wfGuids += $m.AuthorizationWorkflows -split '\|' | ForEach-Object { ($_.Trim()) -replace 'urn:uuid:','' } | Where-Object { $_ } }
    if ($m.AuthenticationWorkflows) { $wfGuids += $m.AuthenticationWorkflows -split '\|' | ForEach-Object { ($_.Trim()) -replace 'urn:uuid:','' } | Where-Object { $_ } }
    foreach ($wg in $wfGuids) {
        if (-not $wfGuidToMprs.ContainsKey($wg)) { $wfGuidToMprs[$wg] = [System.Collections.Generic.List[object]]::new() }
        $wfGuidToMprs[$wg].Add($m)
    }
    foreach ($field in @('PrincipalSet','ResourceCurrentSet','ResourceFinalSet')) {
        $val = $m.$field
        if ($val) {
            $sg = ($val -replace 'urn:uuid:','').Trim()
            if ($sg) {
                if (-not $setGuidToMprs.ContainsKey($sg)) { $setGuidToMprs[$sg] = [System.Collections.Generic.List[object]]::new() }
                $setGuidToMprs[$sg].Add($m)
            }
        }
    }
}
foreach ($w in $customWfs) {
    if ($w.SyncRuleRefs) {
        $refs = $w.SyncRuleRefs -split '\|' | ForEach-Object { $_.Trim() } | Where-Object { $_ }
        foreach ($r in $refs) {
            if (-not $srNameToWfs.ContainsKey($r)) { $srNameToWfs[$r] = [System.Collections.Generic.List[object]]::new() }
            $srNameToWfs[$r].Add($w)
            # Resolve to GUID if possible
            $srObj = $syncRules | Where-Object { $_.DisplayName -eq $r -or $_.ObjectGuid -eq $r } | Select-Object -First 1
            if ($srObj) {
                if (-not $srGuidToWfs.ContainsKey($srObj.ObjectGuid)) { $srGuidToWfs[$srObj.ObjectGuid] = [System.Collections.Generic.List[object]]::new() }
                if ($srGuidToWfs[$srObj.ObjectGuid].IndexOf($w) -lt 0) { $srGuidToWfs[$srObj.ObjectGuid].Add($w) }
            }
        }
    }
}
# Map MPRs to SRs through WFs
foreach ($srGuid in $srGuidToWfs.Keys) {
    foreach ($w in $srGuidToWfs[$srGuid]) {
        if ($wfGuidToMprs.ContainsKey($w.ObjectGuid)) {
            if (-not $srGuidToMprs.ContainsKey($srGuid)) { $srGuidToMprs[$srGuid] = [System.Collections.Generic.List[object]]::new() }
            foreach ($mm in $wfGuidToMprs[$w.ObjectGuid]) {
                if ($srGuidToMprs[$srGuid].IndexOf($mm) -lt 0) { $srGuidToMprs[$srGuid].Add($mm) }
            }
        }
    }
}

Write-Host "  Built relationship maps: $($wfGuidToMprs.Count) WF→MPR, $($setGuidToMprs.Count) Set→MPR, $($srGuidToMprs.Count) SR→MPR"

# ---------- Build MPR analyses ----------
$mprAnalyses = New-Object System.Collections.Generic.List[object]
foreach ($m in $customMprs) {
    $relWfsAction = @()
    $relWfsAuthZ  = @()
    $relWfsAuthN  = @()
    if ($m.ActionWorkflows)         { $relWfsAction = Resolve-WorkflowsFromGuidString $m.ActionWorkflows }
    if ($m.AuthorizationWorkflows)  { $relWfsAuthZ  = Resolve-WorkflowsFromGuidString $m.AuthorizationWorkflows }
    if ($m.AuthenticationWorkflows) { $relWfsAuthN  = Resolve-WorkflowsFromGuidString $m.AuthenticationWorkflows }

    # Sync rules from Action WFs (via SyncRuleRefs)
    $relSrs = @()
    foreach ($w in $relWfsAction) {
        if ($w.SyncRuleRefs) {
            foreach ($r in ($w.SyncRuleRefs -split '\|' | ForEach-Object { $_.Trim() } | Where-Object { $_ })) {
                $srObj = $syncRules | Where-Object { $_.DisplayName -eq $r -or $_.ObjectGuid -eq $r } | Select-Object -First 1
                if ($srObj -and ($relSrs | Where-Object { $_.ObjectGuid -eq $srObj.ObjectGuid }).Count -eq 0) {
                    $relSrs += $srObj
                }
            }
        }
    }

    $prinObj = Resolve-SetObj $m.PrincipalSet
    $resCurr = Resolve-SetObj $m.ResourceCurrentSet
    $resFin  = Resolve-SetObj $m.ResourceFinalSet
    $relSets = @($prinObj, $resCurr, $resFin) | Where-Object { $_ }

    $analysis = [PSCustomObject]@{
        Mpr = $m
        RelWfs = [PSCustomObject]@{ Action=$relWfsAction; AuthZ=$relWfsAuthZ; AuthN=$relWfsAuthN }
        RelSyncRules = $relSrs
        PrincipalSetObj = $prinObj
        ResourceCurrentSetObj = $resCurr
        ResourceFinalSetObj = $resFin
        RelSets = $relSets
        TargetObjectKind = $null
        Patterns = @()
        Narrative = ''
        RelatedMprsSharingScope = @()
    }
    $analysis.TargetObjectKind = Get-MprTargetObjectKind -MprAnalysis $analysis

    # Classify patterns
    $script:_currentMprTargetKind = $analysis.TargetObjectKind
    $analysis.Patterns = @(Get-MprPatterns -Mpr $m -RelWfs $analysis.RelWfs)

    # Build narrative
    $analysis.Narrative = Build-MprNarrative -A $analysis

    $mprAnalyses.Add($analysis)
}

# Related MPRs sharing scope: key = ResourceCurrentSetGuid + ActionType
$scopeIndex = @{}
foreach ($a in $mprAnalyses) {
    $key = "$(($a.Mpr.ResourceCurrentSet -replace 'urn:uuid:','').Trim())|$($a.Mpr.ActionType)"
    if (-not $scopeIndex.ContainsKey($key)) { $scopeIndex[$key] = [System.Collections.Generic.List[object]]::new() }
    $scopeIndex[$key].Add($a)
}
foreach ($a in $mprAnalyses) {
    $key = "$(($a.Mpr.ResourceCurrentSet -replace 'urn:uuid:','').Trim())|$($a.Mpr.ActionType)"
    if ($scopeIndex.ContainsKey($key)) {
        $a.RelatedMprsSharingScope = @($scopeIndex[$key] | Where-Object { $_.Mpr.ObjectGuid -ne $a.Mpr.ObjectGuid })
    }
}

# ---------- Apply MPR recommendations ----------
$mprRecCounter = 0
foreach ($a in $mprAnalyses) {
    $mprRecCounter++
    try {
        $r = New-MprRecommendation -A $a
    } catch {
        Write-Warning "MPR rec failed for '$($a.Mpr.DisplayName)': $_"
        $r = @{
            Short='Manual review (recommendation engine error)'
            Just="Error: $_"
            Conf='Review'
            FullRec = New-FullRec -Title 'Manual Review' -Description $a.Narrative -Steps @('Review manually due to engine error.') -Details @() -Template 'Review' -Limitations @()
            Feasibility = @{ Feasibility='Partial'; Limitations=@(); Adjustments=@() }
            PatternLabel = 'Unclassified'
            PrimaryPattern = 'P9'
            Patterns = @('P9')
        }
    }
    $a.Mpr | Add-Member -NotePropertyName Recommendation -NotePropertyValue $r.Short -Force
    $a.Mpr | Add-Member -NotePropertyName Justification -NotePropertyValue $r.Just -Force
    $a.Mpr | Add-Member -NotePropertyName Confidence -NotePropertyValue $r.Conf -Force
    $a.Mpr | Add-Member -NotePropertyName FullRecommendation -NotePropertyValue $r.FullRec -Force
    $a.Mpr | Add-Member -NotePropertyName PatternIds -NotePropertyValue ($a.Patterns -join ',') -Force
    $a.Mpr | Add-Member -NotePropertyName PatternLabel -NotePropertyValue $r.PatternLabel -Force
    $a.Mpr | Add-Member -NotePropertyName PrimaryPattern -NotePropertyValue $r.PrimaryPattern -Force
    $a.Mpr | Add-Member -NotePropertyName Narrative -NotePropertyValue $a.Narrative -Force
    $a.Mpr | Add-Member -NotePropertyName FeasibilityLabel -NotePropertyValue $r.Feasibility.Feasibility -Force
    $a.Mpr | Add-Member -NotePropertyName FeasibilityLimitations -NotePropertyValue (($r.Feasibility.Limitations) -join ' | ') -Force
}
Write-Host "  Applied recommendations to $mprRecCounter MPRs"

# ---------- Build SR analyses + recommendations ----------
$srAnalyses = New-Object System.Collections.Generic.List[object]
foreach ($sr in $syncRules) {
    $wfRefs = if ($srGuidToWfs.ContainsKey($sr.ObjectGuid)) { @($srGuidToWfs[$sr.ObjectGuid]) } else { @() }
    $mprRefs = if ($srGuidToMprs.ContainsKey($sr.ObjectGuid)) { @($srGuidToMprs[$sr.ObjectGuid]) } else { @() }
    $srA = [PSCustomObject]@{
        Sr = $sr
        TriggeringWfs = $wfRefs
        TriggeringMprs = $mprRefs
        Category = ''
    }
    $srA.Category = Classify-SyncRule -Sr $sr -WfRefCount $wfRefs.Count -MprRefCount $mprRefs.Count

    # Compute per-flow Entra mappings
    if ($sr.FlowRules) {
        $perFlow = @()
        foreach ($f in $sr.FlowRules) {
            $mapping = Get-FlowRuleEntraMapping -Flow $f -SrAnalysis $srA
            $perFlow += [PSCustomObject]@{
                Source = $f.Source; Destination = $f.Destination
                FlowType = $f.FlowType; IsExpression = $f.IsExpression
                Expression = $f.Expression; Condition = $f.Condition
                EntraFamily = $mapping.Family; EntraType = $mapping.Type; EntraNote = $mapping.Note
            }
        }
        $sr | Add-Member -NotePropertyName FlowRulesWithMapping -NotePropertyValue $perFlow -Force
    }

    try {
        $rr = New-SyncRuleRecommendation -SrA $srA
    } catch {
        Write-Warning "SR rec failed for '$($sr.DisplayName)': $_"
        $rr = @{ Short='Manual review'; Just="Error: $_"; Conf='Review'; FullRec=$null; Feasibility=@{Feasibility='Partial';Limitations=@()}; Category='Unknown' }
    }
    $sr | Add-Member -NotePropertyName SyncRuleCategory -NotePropertyValue $srA.Category -Force
    $sr | Add-Member -NotePropertyName Recommendation -NotePropertyValue $rr.Short -Force
    $sr | Add-Member -NotePropertyName Justification -NotePropertyValue $rr.Just -Force
    $sr | Add-Member -NotePropertyName Confidence -NotePropertyValue $rr.Conf -Force
    $sr | Add-Member -NotePropertyName FullRecommendation -NotePropertyValue $rr.FullRec -Force
    $sr | Add-Member -NotePropertyName TriggeringMprNames -NotePropertyValue (($mprRefs | ForEach-Object { $_.DisplayName }) -join ' | ') -Force
    $sr | Add-Member -NotePropertyName TriggeringWfNames -NotePropertyValue (($wfRefs | ForEach-Object { $_.DisplayName }) -join ' | ') -Force
    $srAnalyses.Add($srA)
}
Write-Host "  Applied recommendations to $($srAnalyses.Count) Sync Rules"

# ---------- Build WF usage instances + derived recommendations ----------
foreach ($w in $customWfs) {
    $parentMprs = if ($wfGuidToMprs.ContainsKey($w.ObjectGuid)) { @($wfGuidToMprs[$w.ObjectGuid]) } else { @() }
    $usageInstances = @()
    foreach ($pm in $parentMprs) {
        $phase = 'Action'
        if ($pm.AuthorizationWorkflows -and ($pm.AuthorizationWorkflows -match $w.ObjectGuid)) { $phase = 'Authorization' }
        elseif ($pm.AuthenticationWorkflows -and ($pm.AuthenticationWorkflows -match $w.ObjectGuid)) { $phase = 'Authentication' }
        $usageInstances += [PSCustomObject]@{
            MprName = $pm.DisplayName; MprComponentId = $pm.ComponentId
            Phase = $phase; Action = $pm.ActionType
            PrincipalSet = $(if ($pm.PrincipalSet) { $g=($pm.PrincipalSet -replace 'urn:uuid:','').Trim(); if($guidToName.ContainsKey($g)){$guidToName[$g]}else{$g} })
            ResourceSet = $(if ($pm.ResourceCurrentSet) { $g=($pm.ResourceCurrentSet -replace 'urn:uuid:','').Trim(); if($guidToName.ContainsKey($g)){$guidToName[$g]}else{$g} })
            Recommendation = $pm.Recommendation
        }
    }
    $w | Add-Member -NotePropertyName UsageInstances -NotePropertyValue $usageInstances -Force

    if ($parentMprs.Count -eq 0) {
        $w | Add-Member -NotePropertyName Recommendation -NotePropertyValue 'No custom parent MPR — verify before retiring' -Force
        $w | Add-Member -NotePropertyName Justification -NotePropertyValue 'No enabled custom MPR references this workflow. May be triggered by built-in MPRs, scheduled jobs, or out-of-band invocation.' -Force
        $w | Add-Member -NotePropertyName Confidence -NotePropertyValue 'Review' -Force
        $w | Add-Member -NotePropertyName FullRecommendation -NotePropertyValue (New-FullRec -Title 'Verify Before Retiring' -Description "Workflow '$($w.DisplayName)' (type: $($w.WorkflowType)) is not referenced by any enabled custom Management Policy Rule." -Steps @(
            "1. Confirm with stakeholders whether this workflow is invoked by built-in MPRs, on-demand portal actions, or scheduled jobs.",
            "2. If used: file an issue documenting the trigger and re-run the analysis with that context.",
            "3. If unused: include in the MIM decommission checklist."
        ) -Details @("Activities: $($w.Activities)", "References Sync Rules: $($w.SyncRuleRefs)") -Template 'Orphan-WF' -Limitations @()) -Force
    } else {
        $names = ($parentMprs | Select-Object -First 5 | ForEach-Object { "'$($_.DisplayName)'" }) -join ', '
        $more = if ($parentMprs.Count -gt 5) { " and $($parentMprs.Count - 5) more" } else { '' }
        $w | Add-Member -NotePropertyName Recommendation -NotePropertyValue "See parent MPR(s): $names$more" -Force
        $w | Add-Member -NotePropertyName Justification -NotePropertyValue "This workflow is used by $($parentMprs.Count) MPR(s). Migration recommendation is owned by each parent MPR — see Usage Instances." -Force
        # Confidence = min of all parent MPR confidences (worst case wins)
        $confs = $parentMprs | ForEach-Object { $_.Confidence }
        $wfConf = if ($confs -contains 'No Native Equivalent') { 'No Native Equivalent' } elseif ($confs -contains 'Partial Equivalent') { 'Partial Equivalent' } elseif ($confs -contains 'Direct Equivalent') { 'Direct Equivalent' } else { 'Review' }
        $w | Add-Member -NotePropertyName Confidence -NotePropertyValue $wfConf -Force
        $w | Add-Member -NotePropertyName FullRecommendation -NotePropertyValue (New-FullRec -Title 'Migrate with parent MPR(s)' -Description "Workflow '$($w.DisplayName)' is invoked from $($parentMprs.Count) MPR(s). Migration plan lives with each parent." -Steps @(
            "1. Open each parent MPR (see Usage Instances table below) and follow its consolidated recommendation.",
            "2. This workflow itself is NOT migrated as an independent unit — its activities become LCW tasks / Logic App actions / Access Package settings inside the parent MPR's plan."
        ) -Details @("Activities: $($w.Activities)", "Used in $($parentMprs.Count) MPR(s)") -Template 'WF-Derived' -Limitations @()) -Force
    }
}

# ---------- Build Set usage roles + derived recommendations ----------
foreach ($s in $customSets) {
    $usageRoles = @()
    foreach ($m in $customMprs) {
        $roles = @()
        if ($m.PrincipalSet -and (($m.PrincipalSet -replace 'urn:uuid:','').Trim() -eq $s.ObjectGuid)) { $roles += 'Principal (WHO)' }
        if ($m.ResourceCurrentSet -and (($m.ResourceCurrentSet -replace 'urn:uuid:','').Trim() -eq $s.ObjectGuid)) { $roles += 'Resource Current (WHAT before)' }
        if ($m.ResourceFinalSet -and (($m.ResourceFinalSet -replace 'urn:uuid:','').Trim() -eq $s.ObjectGuid)) { $roles += 'Resource Final (WHAT after)' }
        if ($roles.Count -gt 0) {
            $usageRoles += [PSCustomObject]@{
                MprName = $m.DisplayName; MprComponentId = $m.ComponentId
                Roles = ($roles -join ', '); Action = $m.ActionType
                MPRType = $m.MPRType; Recommendation = $m.Recommendation
            }
        }
    }
    $s | Add-Member -NotePropertyName UsageRoles -NotePropertyValue $usageRoles -Force

    if ($usageRoles.Count -eq 0) {
        $s | Add-Member -NotePropertyName Recommendation -NotePropertyValue 'Unused — candidate for retirement' -Force
        $s | Add-Member -NotePropertyName Justification -NotePropertyValue 'No MPR references this Set.' -Force
        $s | Add-Member -NotePropertyName Confidence -NotePropertyValue 'Review' -Force
        $s | Add-Member -NotePropertyName FullRecommendation -NotePropertyValue (New-FullRec -Title 'Unused Set — Retire' -Description "Set '$($s.DisplayName)' is not referenced by any MPR." -Steps @(
            "1. Confirm via MIM Portal that the set is not used by built-in MPRs or operational scripts.",
            "2. If unused: omit from migration. If still needed for reporting: replicate as a Dynamic Group or saved Graph query."
        ) -Details @("Membership: $($s.MembershipType)") -Template 'Set-Unused' -Limitations @()) -Force
    } else {
        $mprNames = ($usageRoles | Select-Object -First 5 -ExpandProperty MprName | ForEach-Object { "'$_'" }) -join ', '
        $more = if ($usageRoles.Count -gt 5) { " and $($usageRoles.Count - 5) more" } else { '' }
        $rolesUnique = ($usageRoles | ForEach-Object { ($_.Roles -split ', ') } | Select-Object -Unique) -join ' / '
        $s | Add-Member -NotePropertyName Recommendation -NotePropertyValue "See parent MPR(s) [$rolesUnique]: $mprNames$more" -Force
        $s | Add-Member -NotePropertyName Justification -NotePropertyValue "Set is used as $rolesUnique by $($usageRoles.Count) MPR(s). Entra equivalent (Dynamic Group / AU / dynamic AU / static security group) is chosen per parent MPR." -Force
        $s | Add-Member -NotePropertyName Confidence -NotePropertyValue 'Partial Equivalent' -Force
        # Provide hint about Set translation based on filter
        $entraHint = @()
        if ($s.MembershipType -match 'Criteria') {
            $entraHint += 'Criteria-based set → Dynamic Group (if Users/Devices) or Dynamic AU (if Users/Groups).'
        } else {
            $entraHint += 'Manual/explicit set → static Security Group or assigned AU membership.'
        }
        if ($rolesUnique -match 'Principal') { $entraHint += 'When used as Principal: map to the security group used as Access Package requestor scope, or as the assignee of the scoped role.' }
        if ($rolesUnique -match 'Resource') { $entraHint += 'When used as Resource: map to the Administrative Unit scope, or as the Access Package resource role.' }
        $s | Add-Member -NotePropertyName FullRecommendation -NotePropertyValue (New-FullRec -Title 'Migrate with parent MPR(s)' -Description "Set '$($s.DisplayName)' is used by $($usageRoles.Count) MPR(s) in role(s): $rolesUnique." -Steps (@(
            "1. Open each parent MPR (see Usage Roles table below) for the consolidated migration plan."
        ) + ($entraHint | ForEach-Object { "   - $_" })) -Details @("Membership: $($s.MembershipType)", "Filter preview: $((($s.Filter -replace '<[^>]+>','').Trim()).Substring(0,[Math]::Min(180,($s.Filter -replace '<[^>]+>','').Trim().Length)))") -Template 'Set-Derived' -Limitations @()) -Force
    }
}

Write-Host "  Done."
Write-Host ""


# ===== PHASE 7: CSVs =====
Write-Host "Phase 7/8: Writing CSVs..."
$customSchemaRows | Export-Csv "$OutputDir\SchemaAtts.csv" -NoTypeInformation -Force
$customMprs | Select-Object DisplayName,MPRType,Disabled,GrantRight,ActionType,ActionParameters,PrincipalSet,ResourceCurrentSet,ResourceFinalSet,AuthenticationWorkflows,AuthorizationWorkflows,ActionWorkflows,Recommendation,Justification,Confidence | Export-Csv "$OutputDir\ManagementPolicyRules.csv" -NoTypeInformation -Force
$customWfs | Select-Object DisplayName,WorkflowType,Activities,HasEmbeddedScript,ReferencedAttributes,HasSyncRuleScope,Recommendation,Justification,Confidence | Export-Csv "$OutputDir\Workflows.csv" -NoTypeInformation -Force
$customSets | Select-Object DisplayName,Description,MembershipType,Filter,ReferencedAttributes,Recommendation,Justification,Confidence | Export-Csv "$OutputDir\Sets.csv" -NoTypeInformation -Force
$syncRules | Select-Object DisplayName,Direction,ConnectedSystemName,ConnectedObjectType,MetaverseObjectType,Precedence,Recommendation,Justification,Confidence | Export-Csv "$OutputDir\SynchronizationRules.csv" -NoTypeInformation -Force
$mas | Select-Object DisplayName,MAType | Export-Csv "$OutputDir\ManagementAgents.csv" -NoTypeInformation -Force
$edges | Export-Csv "$OutputDir\DependencyGraph.csv" -NoTypeInformation -Force
Write-Host "  CSVs written."
Write-Host ""

# ===== PHASE 8: HTML Report =====
Write-Host "Phase 8/8: Generating HTML report..."

# --- Precompute relationship lookup maps for O(1) access in HTML generation ---
$wfGuidToMprs = @{}   # WorkflowGuid -> list of MPRs referencing it
$setGuidToMprs = @{}  # SetGuid -> list of MPRs referencing it
$wfGuidToSets = @{}   # WorkflowGuid -> sets used by MPRs that trigger this WF
$wfGuidToSyncRules = @{}  # WorkflowGuid -> sync rules referenced in this WF
$attrToWfs = @{}      # AttributeName -> workflows that reference it
$attrToMprs = @{}     # AttributeName -> MPRs that reference it (via ResourceAttributes)

foreach ($m in $customMprs) {
    # Map Workflows -> MPRs
    $wfGuids = @()
    if ($m.ActionWorkflows) { $wfGuids += $m.ActionWorkflows -split '\|' | ForEach-Object { ($_.Trim()) -replace 'urn:uuid:','' } | Where-Object { $_ } }
    if ($m.AuthorizationWorkflows) { $wfGuids += $m.AuthorizationWorkflows -split '\|' | ForEach-Object { ($_.Trim()) -replace 'urn:uuid:','' } | Where-Object { $_ } }
    if ($m.AuthenticationWorkflows) { $wfGuids += $m.AuthenticationWorkflows -split '\|' | ForEach-Object { ($_.Trim()) -replace 'urn:uuid:','' } | Where-Object { $_ } }
    foreach ($wg in $wfGuids) {
        if (-not $wfGuidToMprs.ContainsKey($wg)) { $wfGuidToMprs[$wg] = [System.Collections.Generic.List[object]]::new() }
        $wfGuidToMprs[$wg].Add($m)
    }
    # Map Sets -> MPRs
    $setGuids = @()
    foreach ($field in @('PrincipalSet','ResourceCurrentSet','ResourceFinalSet')) {
        $val = $m.$field
        if ($val) { $setGuids += ($val -replace 'urn:uuid:','').Trim() }
    }
    foreach ($sg in $setGuids) {
        if ($sg) {
            if (-not $setGuidToMprs.ContainsKey($sg)) { $setGuidToMprs[$sg] = [System.Collections.Generic.List[object]]::new() }
            $setGuidToMprs[$sg].Add($m)
        }
    }
    # Map Attributes -> MPRs
    if ($m.ResourceAttributes) {
        $attrs = $m.ResourceAttributes -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ }
        foreach ($a in $attrs) {
            if (-not $attrToMprs.ContainsKey($a)) { $attrToMprs[$a] = [System.Collections.Generic.List[object]]::new() }
            $attrToMprs[$a].Add($m)
        }
    }
}
foreach ($w in $customWfs) {
    # Map WF -> SyncRules (from SyncRuleRefs extracted in Phase 2)
    if ($w.SyncRuleRefs) {
        $refs = $w.SyncRuleRefs -split '\|' | ForEach-Object { $_.Trim() } | Where-Object { $_ }
        if ($refs.Count -gt 0) { $wfGuidToSyncRules[$w.ObjectGuid] = $refs }
    }
    # Map WF -> Sets (via MPRs that trigger this WF)
    if ($wfGuidToMprs.ContainsKey($w.ObjectGuid)) {
        $relSets = [System.Collections.Generic.List[object]]::new()
        foreach ($relMpr in $wfGuidToMprs[$w.ObjectGuid]) {
            foreach ($field in @('PrincipalSet','ResourceCurrentSet','ResourceFinalSet')) {
                $val = $relMpr.$field
                if ($val) {
                    $val = ($val -replace 'urn:uuid:','').Trim()
                    $matchedSet = $customSets | Where-Object { $_.ObjectGuid -eq $val } | Select-Object -First 1
                    if ($matchedSet -and $relSets.IndexOf($matchedSet) -lt 0) { $relSets.Add($matchedSet) }
                }
            }
        }
        if ($relSets.Count -gt 0) { $wfGuidToSets[$w.ObjectGuid] = $relSets }
    }
    # Map Attributes -> Workflows
    if ($w.ReferencedAttributes) {
        $attrs = $w.ReferencedAttributes -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ }
        foreach ($a in $attrs) {
            if (-not $attrToWfs.ContainsKey($a)) { $attrToWfs[$a] = [System.Collections.Generic.List[object]]::new() }
            $attrToWfs[$a].Add($w)
        }
    }
}
Write-Host "  Precomputed relationship maps: $($wfGuidToMprs.Count) WF->MPR, $($setGuidToMprs.Count) Set->MPR, $($attrToWfs.Count) Attr->WF"

$totalCustom = $customSchemaRows.Count+ $customMprs.Count + $customWfs.Count + $customSets.Count + $syncRules.Count
$directCount = @($customSchemaRows | Where-Object {$_.Confidence -eq 'Direct Equivalent'}).Count + @($customMprs | Where-Object {$_.Confidence -eq 'Direct Equivalent'}).Count + @($customWfs | Where-Object {$_.Confidence -eq 'Direct Equivalent'}).Count + @($customSets | Where-Object {$_.Confidence -eq 'Direct Equivalent'}).Count + @($syncRules | Where-Object {$_.Confidence -eq 'Direct Equivalent'}).Count
$partialCount = @($customSchemaRows | Where-Object {$_.Confidence -eq 'Partial Equivalent'}).Count + @($customMprs | Where-Object {$_.Confidence -eq 'Partial Equivalent'}).Count + @($customWfs | Where-Object {$_.Confidence -eq 'Partial Equivalent'}).Count + @($syncRules | Where-Object {$_.Confidence -eq 'Partial Equivalent'}).Count
$gapCount = @($customSchemaRows | Where-Object {$_.Confidence -eq 'No Native Equivalent'}).Count + @($customMprs | Where-Object {$_.Confidence -eq 'No Native Equivalent'}).Count
$reviewCount = $totalCustom - $directCount - $partialCount - $gapCount

$personAttrs = @($customSchemaRows | Where-Object { $_.ObjectType -eq 'Person' }).Count
$groupAttrs = @($customSchemaRows | Where-Object { $_.ObjectType -eq 'Group' }).Count
$otherAttrs = $customSchemaRows.Count - $personAttrs - $groupAttrs
$reqMprs = @($customMprs | Where-Object { $_.MPRType -eq 'Request' }).Count
$stMprs2 = $customMprs.Count - $reqMprs

$sb = [System.Text.StringBuilder]::new(500000)

function Badge($conf) {
    switch ($conf) {
        'Direct Equivalent' { '<span class="badge badge-direct">Direct</span>' }
        'Partial Equivalent' { '<span class="badge badge-partial">Partial</span>' }
        'No Native Equivalent' { '<span class="badge badge-gap">Gap</span>' }
        'Review' { '<span class="badge badge-review">Review</span>' }
        default { '<span class="badge badge-na">N/A</span>' }
    }
}

# Helper: render FullRec hashtable to HTML
function Render-FullRec($fr) {
    if (-not $fr) { return '<p><em>No detailed recommendation available.</em></p>' }
    $h = "<h4 class='fr-title'>$([System.Web.HttpUtility]::HtmlEncode($fr.Title))</h4>"
    if ($fr.Description) {
        $h += "<div class='fr-desc'><h5>What This Combination Is Doing Today In MIM</h5><p>$([System.Web.HttpUtility]::HtmlEncode($fr.Description))</p></div>"
    }
    $h += '<div class="fr-steps"><h5>Entra ID Recommendation (Implementation Steps)</h5><ol>'
    foreach ($step in $fr.Steps) { $h += "<li>$([System.Web.HttpUtility]::HtmlEncode($step))</li>" }
    $h += '</ol></div>'
    if ($fr.Details -and $fr.Details.Count -gt 0) {
        $h += '<div class="fr-details"><h5>Additional Details (Resolved Values)</h5><ul>'
        foreach ($d in $fr.Details) { $h += "<li>$([System.Web.HttpUtility]::HtmlEncode($d))</li>" }
        $h += '</ul></div>'
    }
    if ($fr.Limitations -and @($fr.Limitations).Count -gt 0) {
        $h += '<div class="fr-limits"><h5>⚠ Entra Feasibility Notes / Limitations</h5><ul>'
        foreach ($l in $fr.Limitations) { if ($l) { $h += "<li>$([System.Web.HttpUtility]::HtmlEncode($l))</li>" } }
        $h += '</ul></div>'
    }
    return $h
}

# Helper: render related component link
function Render-RelLink($componentId, $displayName, $badgeClass, $badgeLabel, $recommendation, $confidence) {
    $eName = [System.Web.HttpUtility]::HtmlEncode($displayName)
    $eRec = [System.Web.HttpUtility]::HtmlEncode($recommendation)
    $cb = Badge $confidence
    return "<li><span class='badge $badgeClass'>$badgeLabel</span> <a class='cmp-link' data-target='$componentId'>$eName</a> <span class='rel-rec'>$eRec</span> $cb</li>"
}

# HTML Head
[void]$sb.Append(@"
<!DOCTYPE html><html lang="en"><head><meta charset="UTF-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>MIM to Entra ID - Migration Report</title>
<style>
:root{--pri:#0078d4;--nav:#1a1a2e;--ok:#107c10;--warn:#ff8c00;--err:#d13438;--purp:#8764b8;--bg:#faf9f8;--card:#fff;--txt:#323130;--gray:#605e5c;--brd:#edebe9}
*{box-sizing:border-box;margin:0;padding:0}body{font-family:"Segoe UI",system-ui,sans-serif;background:var(--bg);color:var(--txt);line-height:1.5}
nav{position:sticky;top:0;z-index:100;background:var(--nav);padding:.7rem 2rem;display:flex;align-items:center;gap:2rem;box-shadow:0 2px 4px rgba(0,0,0,.2)}
nav a{color:#fff;text-decoration:none;font-size:.85rem;opacity:.85}nav a:hover{opacity:1}.nav-t{color:#fff;font-weight:700;font-size:1.1rem;margin-right:auto}
.ctr{max-width:1400px;margin:0 auto;padding:2rem}.grid{display:grid;grid-template-columns:repeat(auto-fit,minmax(180px,1fr));gap:1rem;margin:1.5rem 0}
.card{background:var(--card);border-radius:8px;padding:1.2rem;box-shadow:0 2px 8px rgba(0,0,0,.08);border-left:4px solid var(--pri)}
.card h3{font-size:1.8rem;margin-bottom:.2rem}.card p{color:var(--gray);font-size:.8rem}
.card.ok{border-left-color:var(--ok)}.card.warn{border-left-color:var(--warn)}.card.err{border-left-color:var(--err)}.card.purp{border-left-color:var(--purp)}
h2{font-size:1.3rem;margin:2rem 0 1rem;padding-bottom:.4rem;border-bottom:2px solid var(--pri)}
.badge{display:inline-block;padding:2px 8px;border-radius:12px;font-size:.72rem;font-weight:600;color:#fff;white-space:nowrap}
.badge-direct{background:var(--ok)}.badge-partial{background:var(--warn)}.badge-gap{background:var(--err)}.badge-review{background:var(--purp)}.badge-na{background:var(--gray)}
.badge-req{background:var(--pri)}.badge-st{background:var(--purp)}.badge-act{background:var(--ok)}.badge-scr{background:var(--err)}
.sb{width:100%;padding:.5rem 1rem;border:1px solid var(--brd);border-radius:6px;font-size:.9rem;margin-bottom:.8rem}.sb:focus{outline:none;border-color:var(--pri)}
table{width:100%;border-collapse:collapse;font-size:.82rem}thead{background:var(--nav);color:#fff}
th{padding:.5rem .6rem;text-align:left;cursor:pointer;white-space:nowrap}td{padding:.4rem .6rem;border-bottom:1px solid var(--brd);vertical-align:top}
tr:hover:not(.dp){background:rgba(0,120,212,.04)}.tw{max-height:550px;overflow-y:auto;border-radius:8px;box-shadow:0 2px 8px rgba(0,0,0,.08);background:var(--card);margin-bottom:2rem}
.dp{display:none;background:#f3f2f1}.dp.open{display:table-row}.dc{padding:1rem 1.5rem;border-left:4px solid var(--pri)}
.dc h4{margin-bottom:.4rem;color:var(--pri);font-size:.9rem}.dc p{margin-bottom:.6rem;font-size:.85rem}
.rl{list-style:none;padding:0}.rl li{padding:.3rem 0;border-bottom:1px solid var(--brd);display:flex;align-items:center;gap:.5rem;font-size:.82rem;flex-wrap:wrap}
.jl{color:var(--pri);text-decoration:none;font-size:.78rem;margin-left:auto}.jl:hover{text-decoration:underline}
.cmp-link{color:var(--pri);text-decoration:none;cursor:pointer;font-weight:600}.cmp-link:hover{text-decoration:underline}
.rel-rec{color:var(--gray);font-size:.78rem;font-style:italic;margin-left:.5rem}
.fr-title{color:var(--pri);font-size:1rem;margin-bottom:.8rem;border-bottom:1px solid var(--brd);padding-bottom:.3rem}
.fr-desc{background:rgba(50,49,48,.04);border-left:3px solid var(--gray);border-radius:4px;padding:.7rem 1rem;margin-bottom:1rem}
.fr-desc h5{color:var(--gray);font-size:.82rem;margin-bottom:.3rem;text-transform:uppercase;letter-spacing:.5px}
.fr-desc p{font-size:.84rem;line-height:1.6;color:var(--txt)}
.fr-steps{margin-bottom:1rem}.fr-steps h5{color:var(--txt);font-size:.85rem;margin-bottom:.4rem}
.fr-steps ol{padding-left:1.5rem;font-size:.83rem;line-height:1.7}.fr-steps li{margin-bottom:.3rem}
.fr-details{background:rgba(0,120,212,.03);border-radius:6px;padding:.8rem 1rem;margin-bottom:1rem}
.fr-details h5{color:var(--txt);font-size:.85rem;margin-bottom:.4rem}
.fr-details ul{padding-left:1.2rem;font-size:.82rem;line-height:1.6}.fr-details li{margin-bottom:.2rem}
.fr-limits{background:rgba(255,140,0,.08);border-left:3px solid var(--warn);border-radius:4px;padding:.7rem 1rem;margin-bottom:1rem}
.fr-limits h5{color:var(--warn);font-size:.82rem;margin-bottom:.4rem;text-transform:uppercase;letter-spacing:.5px}
.fr-limits ul{padding-left:1.2rem;font-size:.82rem;line-height:1.6}.fr-limits li{margin-bottom:.2rem}
.pattern-badge{display:inline-block;padding:2px 8px;border-radius:4px;font-size:.7rem;font-weight:600;color:#fff;background:var(--purp);white-space:nowrap;margin-right:.3rem}
.pattern-P0{background:var(--gray)}.pattern-P1a,.pattern-P1b,.pattern-P1c,.pattern-P1d,.pattern-P1e{background:var(--ok)}
.pattern-P2{background:var(--pri)}.pattern-P3,.pattern-P3a,.pattern-P3b,.pattern-P4{background:#4a90c2}
.pattern-P5{background:#8764b8}.pattern-P6a,.pattern-P6b{background:#e3008c}
.pattern-P7{background:#00bcf2}.pattern-P8{background:var(--err)}.pattern-P9{background:var(--gray)}
.usage-table{width:100%;border-collapse:collapse;margin:.5rem 0 1rem;font-size:.8rem}
.usage-table th{background:var(--pri);color:#fff;padding:.4rem .6rem;text-align:left;font-weight:600}
.usage-table td{padding:.4rem .6rem;border-bottom:1px solid var(--brd);vertical-align:top}
.usage-table tr:hover{background:rgba(0,120,212,.04)}
.usage-table .cmp-link{color:var(--pri);cursor:pointer;text-decoration:underline}
.scope-box{background:rgba(0,120,212,.04);border-radius:6px;padding:.6rem 1rem;margin:.5rem 0 1rem;font-size:.82rem}
.scope-box strong{color:var(--pri)}
.flow-table{width:100%;border-collapse:collapse;margin:.5rem 0 1rem;font-size:.78rem}
.flow-table th{background:var(--purp);color:#fff;padding:.35rem .5rem;text-align:left}
.flow-table td{padding:.35rem .5rem;border-bottom:1px solid var(--brd);vertical-align:top}
.flow-table .ftype{font-weight:600;color:var(--purp)}
.flow-table .fnote{font-size:.75rem;color:var(--gray);font-style:italic}
.collapse-section{margin:.5rem 0}
.collapse-header{cursor:pointer;padding:.4rem .6rem;background:#f3f2f1;border-radius:4px;font-size:.85rem;font-weight:600;color:var(--pri);user-select:none}
.collapse-header:hover{background:#edebe9}
.collapse-header::before{content:'▸ ';display:inline-block;transition:transform .15s}
.collapse-section.open .collapse-header::before{transform:rotate(90deg)}
.collapse-body{display:none;padding:.5rem .6rem}
.collapse-section.open .collapse-body{display:block}
.clk{cursor:pointer}
@media print{nav{display:none}.tw{max-height:none;overflow:visible}}
</style></head><body>
<nav><span class="nav-t">MIM &rarr; Entra ID Migration (v3.2 MPR-Centric)</span>
<a href="#dash">Dashboard</a><a href="#attrs">Attributes</a><a href="#mprs">Migration Patterns</a><a href="#wfs">Workflows</a><a href="#sets">Sets</a><a href="#srs">Sync Rules</a><a href="#gaps">Gaps</a></nav>
<div class="ctr">
<h1 id="dash">MIM to Entra ID &mdash; Migration Analysis Report</h1>
<p style="color:var(--gray);margin-bottom:1rem">Generated: $(Get-Date -Format 'yyyy-MM-dd HH:mm') | Mode: Heuristic | Schema: $(Split-Path $SchemaPath -Leaf) | Data: $(Split-Path $DataPath -Leaf) ($('{0:N0}' -f ((Get-Item $DataPath).Length/1MB)) MB)</p>
<div class="grid">
<div class="card"><h3>$totalCustom</h3><p>Custom Components</p></div>
<div class="card ok"><h3>$directCount</h3><p>Direct Equivalent</p></div>
<div class="card warn"><h3>$partialCount</h3><p>Partial Equivalent</p></div>
<div class="card err"><h3>$gapCount</h3><p>No Native Equivalent</p></div>
<div class="card purp"><h3>$reviewCount</h3><p>Needs Review</p></div>
</div>
<div class="grid">
<div class="card"><h3>$($customSchemaRows.Count)</h3><p>Custom Attrs ($personAttrs Person, $groupAttrs Group)</p></div>
<div class="card"><h3>$($customMprs.Count)</h3><p>MPRs ($reqMprs Req, $stMprs2 SetTrans)</p></div>
<div class="card"><h3>$($customWfs.Count)</h3><p>Workflows</p></div>
<div class="card"><h3>$($customSets.Count)</h3><p>Sets</p></div>
<div class="card"><h3>$($syncRules.Count)</h3><p>Sync Rules</p></div>
<div class="card"><h3>$($edges.Count)</h3><p>Dependency Edges</p></div>
</div>
"@)

# ATTRIBUTES
[void]$sb.Append("<h2 id='attrs'>Custom Attributes ($($customSchemaRows.Count))</h2>")
[void]$sb.Append('<input type="text" class="sb" placeholder="Search attributes..." onkeyup="ft(this,''at'')">')
[void]$sb.Append('<div class="tw"><table id="at"><thead><tr><th>Attribute</th><th>Type</th><th>Object</th><th>Used In</th><th>Recommendation</th><th>Justification</th><th>Conf</th></tr></thead><tbody>')
foreach ($row in $customSchemaRows) {
    $ui = @()
    if ($row.UsedInRequestMPR -eq 'Yes') { $ui += '<span class="badge badge-req">MPR</span>' }
    if ($row.UsedInSetFilter -eq 'Yes') { $ui += '<span class="badge badge-act">Set</span>' }
    if ($row.UsedInWorkflow -eq 'Yes') { $ui += '<span class="badge badge-st">WF</span>' }
    $uis = if ($ui) { $ui -join ' ' } else { '-' }
    [void]$sb.Append("<tr class='clk' data-id='$($row.ComponentId)' onclick='td(this)'><td>$($row.AttributeName)</td><td>$($row.DataType)</td><td>$($row.ObjectType)</td><td>$uis</td><td>$([System.Web.HttpUtility]::HtmlEncode($row.Recommendation))</td><td>$([System.Web.HttpUtility]::HtmlEncode($row.Justification))</td><td>$(Badge $row.Confidence)</td></tr>")
    # Detail panel with full recommendation and related components (precomputed maps)
    $frHtml = Render-FullRec $row.FullRec
    $rh = ''; $relCount = 0; $maxRel = 20
    # Related MPRs (from precomputed map)
    $rels = if ($attrToMprs.ContainsKey($row.AttributeName)) { $attrToMprs[$row.AttributeName] } else { @() }
    foreach ($rm in $rels) { if ($relCount -ge $maxRel) { break }; $rh += Render-RelLink $rm.ComponentId $rm.DisplayName 'badge-req' 'MPR' $rm.Recommendation $rm.Confidence; $relCount++ }
    # Related Workflows (from precomputed map)
    $relWfs = if ($attrToWfs.ContainsKey($row.AttributeName)) { $attrToWfs[$row.AttributeName] } else { @() }
    foreach ($rw in $relWfs) { if ($relCount -ge $maxRel) { break }; $rh += Render-RelLink $rw.ComponentId $rw.DisplayName 'badge-act' 'Workflow' $rw.Recommendation $rw.Confidence; $relCount++ }
    # Related Sets
    $relSets = $customSets | Where-Object { $_.ReferencedAttributes -and ($_.ReferencedAttributes -split ',' | ForEach-Object { $_.Trim() }) -contains $row.AttributeName }
    foreach ($rs in $relSets) { if ($relCount -ge $maxRel) { break }; $rh += Render-RelLink $rs.ComponentId $rs.DisplayName 'badge-st' 'Set' $rs.Recommendation $rs.Confidence; $relCount++ }
    $totalRel = $rels.Count + $relWfs.Count + @($relSets).Count
    if ($relCount -ge $maxRel -and $totalRel -gt $maxRel) { $rh += "<li><em>Showing $maxRel of $totalRel related components</em></li>" }
    if (-not $rh) { $rh = '<li>No related components found</li>' }
    [void]$sb.Append("<tr class='dp'><td colspan='7'><div class='dc'>$frHtml<h4>Related Components</h4><ul class='rl'>$rh</ul></div></td></tr>")
}
[void]$sb.Append('</tbody></table></div>')

# MPRs — Migration Patterns (MPR-centric v3.2)
[void]$sb.Append("<h2 id='mprs'>Migration Patterns — Management Policy Rules ($($customMprs.Count))</h2>")
[void]$sb.Append("<p style='font-size:.85rem;color:var(--gray);margin-bottom:.8rem'>Each MPR is the unit of migration. Click a row to see the consolidated recommendation derived from analyzing the MPR's principal/resource Sets, action/authorization/authentication Workflows, and any Sync Rules they trigger together. Feasibility limitations are surfaced inline.</p>")
[void]$sb.Append('<input type="text" class="sb" placeholder="Search MPRs..." onkeyup="ft(this,''mt'')">')
[void]$sb.Append('<div class="tw"><table id="mt"><thead><tr><th>Name</th><th>Type</th><th>Pattern</th><th>Action</th><th>Grant</th><th>Recommendation</th><th>Conf</th></tr></thead><tbody>')
foreach ($m in $customMprs) {
    $tb = if ($m.MPRType -eq 'Request') { '<span class="badge badge-req">Request</span>' } else { '<span class="badge badge-st">SetTrans</span>' }
    $gr = if ($m.GrantRight -match 'True') { 'Yes' } else { 'No' }
    $patternBadges = ''
    if ($m.PatternIds) {
        foreach ($pat in ($m.PatternIds -split ',')) {
            $pat = $pat.Trim(); if (-not $pat) { continue }
            $pName = if ($script:PatternNames.ContainsKey($pat)) { $script:PatternNames[$pat] } else { $pat }
            $patternBadges += "<span class='pattern-badge pattern-$pat' title='$([System.Web.HttpUtility]::HtmlEncode($pName))'>$pat</span>"
        }
    }
    [void]$sb.Append("<tr class='clk' data-id='$($m.ComponentId)' onclick='td(this)'><td>$([System.Web.HttpUtility]::HtmlEncode($m.DisplayName))</td><td>$tb</td><td>$patternBadges</td><td>$($m.ActionType)</td><td>$gr</td><td>$([System.Web.HttpUtility]::HtmlEncode($m.Recommendation))</td><td>$(Badge $m.Confidence)</td></tr>")

    # ---- Detail panel (MPR-centric: Narrative + Scope + Collapsed Related + Full Recommendation) ----
    $frHtml = Render-FullRec $m.FullRecommendation

    # Resolve scope names/filters
    $prinG = ($m.PrincipalSet -replace 'urn:uuid:','').Trim()
    $resG  = ($m.ResourceCurrentSet -replace 'urn:uuid:','').Trim()
    $resFG = ($m.ResourceFinalSet -replace 'urn:uuid:','').Trim()
    $prinName = if ($prinG -and $guidToName.ContainsKey($prinG)) { $guidToName[$prinG] } else { '(any requestor)' }
    $resName  = if ($resG  -and $guidToName.ContainsKey($resG))  { $guidToName[$resG]  } else { '(any resource)' }
    $resFName = if ($resFG -and $guidToName.ContainsKey($resFG)) { $guidToName[$resFG] } else { '' }
    $prinFilter = ''; $resFilter = ''
    $prinObj = $customSets | Where-Object { $_.ObjectGuid -eq $prinG } | Select-Object -First 1
    $resObj  = $customSets | Where-Object { $_.ObjectGuid -eq $resG } | Select-Object -First 1
    if ($prinObj -and $prinObj.Filter) { $prinFilter = ([System.Web.HttpUtility]::HtmlDecode($prinObj.Filter) -replace '<[^>]+>','').Trim() }
    if ($resObj  -and $resObj.Filter)  { $resFilter  = ([System.Web.HttpUtility]::HtmlDecode($resObj.Filter)  -replace '<[^>]+>','').Trim() }
    $scopeBox = "<div class='scope-box'><strong>Scope (resolved)</strong><br/>" +
                "&bull; <strong>Principal (WHO):</strong> $([System.Web.HttpUtility]::HtmlEncode($prinName))" + $(if($prinFilter){" — filter: <code>$([System.Web.HttpUtility]::HtmlEncode($prinFilter.Substring(0,[Math]::Min(220,$prinFilter.Length))))</code>"}else{''}) + "<br/>" +
                "&bull; <strong>Resource (WHAT):</strong> $([System.Web.HttpUtility]::HtmlEncode($resName))" + $(if($resFilter){" — filter: <code>$([System.Web.HttpUtility]::HtmlEncode($resFilter.Substring(0,[Math]::Min(220,$resFilter.Length))))</code>"}else{''}) + "<br/>" +
                $(if($resFName){"&bull; <strong>Resource Final:</strong> $([System.Web.HttpUtility]::HtmlEncode($resFName))<br/>"}else{''}) +
                "&bull; <strong>Action:</strong> $($m.ActionType)" + $(if($m.ActionParameters){" on attributes <code>$([System.Web.HttpUtility]::HtmlEncode($m.ActionParameters))</code>"}else{''}) +
                "</div>"

    # Collapsed Related Workflows
    $relWfsHtml = ''
    $allWfPhases = @(
        @{ Field='ActionWorkflows'; Phase='Action'; Badge='badge-act' }
        @{ Field='AuthorizationWorkflows'; Phase='Authorization'; Badge='badge-st' }
        @{ Field='AuthenticationWorkflows'; Phase='Authentication'; Badge='badge-review' }
    )
    $wfCount = 0
    foreach ($phase in $allWfPhases) {
        if (-not $m.($phase.Field)) { continue }
        foreach ($ref in ($m.($phase.Field) -split '\|')) {
            $ref = $ref.Trim() -replace 'urn:uuid:',''
            if (-not $ref) { continue }
            $wo = $customWfs | Where-Object { $_.ObjectGuid -eq $ref } | Select-Object -First 1
            $wfName = if ($wo) { $wo.DisplayName } elseif ($guidToName.ContainsKey($ref)) { $guidToName[$ref] + ' (built-in)' } else { $ref.Substring(0,[Math]::Min(8,$ref.Length)) }
            $wfActs = if ($wo) { $wo.Activities } else { '(not resolved)' }
            $wfSr   = if ($wo -and $wo.SyncRuleRefs) { $wo.SyncRuleRefs -replace '\|',', ' } else { '' }
            $idAttr = if ($wo) { "data-target='$($wo.ComponentId)'" } else { '' }
            $linkOpen = if ($wo) { "<a class='cmp-link' $idAttr>" } else { '' }
            $linkClose = if ($wo) { '</a>' } else { '' }
            $relWfsHtml += "<tr><td><span class='badge $($phase.Badge)'>$($phase.Phase)</span></td><td>$linkOpen$([System.Web.HttpUtility]::HtmlEncode($wfName))$linkClose</td><td>$([System.Web.HttpUtility]::HtmlEncode($wfActs))</td><td>$([System.Web.HttpUtility]::HtmlEncode($wfSr))</td></tr>"
            $wfCount++
        }
    }
    $wfsSection = if ($wfCount -gt 0) {
        "<div class='collapse-section'><div class='collapse-header' onclick='tc(this)'>Related Workflows ($wfCount)</div><div class='collapse-body'><table class='usage-table'><thead><tr><th>Phase</th><th>Workflow</th><th>Activities</th><th>Triggers Sync Rule(s)</th></tr></thead><tbody>$relWfsHtml</tbody></table></div></div>"
    } else { '' }

    # Collapsed Related Sync Rules (via Action WFs)
    $relSrsHtml = ''; $srCount = 0
    if ($m.ActionWorkflows) {
        foreach ($ref in ($m.ActionWorkflows -split '\|')) {
            $ref = $ref.Trim() -replace 'urn:uuid:',''
            $wo = $customWfs | Where-Object { $_.ObjectGuid -eq $ref } | Select-Object -First 1
            if ($wo -and $wo.SyncRuleRefs) {
                foreach ($srRef in ($wo.SyncRuleRefs -split '\|')) {
                    $srRef = $srRef.Trim(); if (-not $srRef) { continue }
                    $srObj = $syncRules | Where-Object { $_.DisplayName -eq $srRef -or $_.ObjectGuid -eq $srRef } | Select-Object -First 1
                    if ($srObj) {
                        $dirL = if ($srObj.DirectionLabel) { $srObj.DirectionLabel } else { $srObj.Direction }
                        $sysN = if ($srObj.ConnectedSystemName) { $srObj.ConnectedSystemName } else { 'n/a' }
                        $frc = if ($srObj.FlowRuleCount) { $srObj.FlowRuleCount } else { 0 }
                        $relSrsHtml += "<tr><td><a class='cmp-link' data-target='$($srObj.ComponentId)'>$([System.Web.HttpUtility]::HtmlEncode($srObj.DisplayName))</a></td><td>$dirL</td><td>$([System.Web.HttpUtility]::HtmlEncode($sysN))</td><td>$($srObj.ConnectedObjectType) &rarr; $($srObj.MetaverseObjectType)</td><td>$frc flow rule(s)</td></tr>"
                        $srCount++
                    }
                }
            }
        }
    }
    $srsSection = if ($srCount -gt 0) {
        "<div class='collapse-section'><div class='collapse-header' onclick='tc(this)'>Related Sync Rules ($srCount)</div><div class='collapse-body'><table class='usage-table'><thead><tr><th>Sync Rule</th><th>Direction</th><th>Connected System</th><th>Object Map</th><th>Flows</th></tr></thead><tbody>$relSrsHtml</tbody></table></div></div>"
    } else { '' }

    # Collapsed Related Sets
    $relSetsHtml = ''; $setCount = 0
    foreach ($sf in @(@{Field='PrincipalSet';Role='Principal'}, @{Field='ResourceCurrentSet';Role='Resource Current'}, @{Field='ResourceFinalSet';Role='Resource Final'})) {
        $sref = $m.($sf.Field)
        if (-not $sref) { continue }
        $sref = $sref -replace 'urn:uuid:',''
        $so = $customSets | Where-Object { $_.ObjectGuid -eq $sref } | Select-Object -First 1
        $sName = if ($so) { $so.DisplayName } elseif ($guidToName.ContainsKey($sref)) { $guidToName[$sref] + ' (built-in)' } else { $sref.Substring(0,[Math]::Min(8,$sref.Length)) }
        $sFilter = if ($so -and $so.Filter) { ([System.Web.HttpUtility]::HtmlDecode($so.Filter) -replace '<[^>]+>','').Trim() } else { '' }
        $sFilterShort = if ($sFilter) { $sFilter.Substring(0,[Math]::Min(200,$sFilter.Length)) } else { '' }
        $sLink = if ($so) { "<a class='cmp-link' data-target='$($so.ComponentId)'>$([System.Web.HttpUtility]::HtmlEncode($sName))</a>" } else { [System.Web.HttpUtility]::HtmlEncode($sName) }
        $relSetsHtml += "<tr><td><span class='badge badge-st'>$($sf.Role)</span></td><td>$sLink</td><td><code style='font-size:.75rem'>$([System.Web.HttpUtility]::HtmlEncode($sFilterShort))</code></td></tr>"
        $setCount++
    }
    $setsSection = if ($setCount -gt 0) {
        "<div class='collapse-section'><div class='collapse-header' onclick='tc(this)'>Sets used ($setCount)</div><div class='collapse-body'><table class='usage-table'><thead><tr><th>Role</th><th>Set</th><th>Filter (XPath)</th></tr></thead><tbody>$relSetsHtml</tbody></table></div></div>"
    } else { '' }

    # Related MPRs sharing scope (heuristic: same ResourceCurrentSet + ActionType)
    $relatedMprsHtml = ''
    $relMprCount = 0
    if ($m.ResourceCurrentSet -and $m.ActionType) {
        $myKey = "$resG|$($m.ActionType)"
        foreach ($other in $customMprs) {
            if ($other.ObjectGuid -eq $m.ObjectGuid) { continue }
            $otherKey = "$(($other.ResourceCurrentSet -replace 'urn:uuid:','').Trim())|$($other.ActionType)"
            if ($otherKey -eq $myKey -and $resG) {
                $relatedMprsHtml += "<tr><td><a class='cmp-link' data-target='$($other.ComponentId)'>$([System.Web.HttpUtility]::HtmlEncode($other.DisplayName))</a></td><td>$($other.MPRType)</td><td>$([System.Web.HttpUtility]::HtmlEncode($other.Recommendation))</td><td>$(Badge $other.Confidence)</td></tr>"
                $relMprCount++
                if ($relMprCount -ge 20) { break }
            }
        }
    }
    $relMprsSection = if ($relMprCount -gt 0) {
        "<div class='collapse-section'><div class='collapse-header' onclick='tc(this)'>Related MPRs sharing scope ($relMprCount)</div><div class='collapse-body'><table class='usage-table'><thead><tr><th>MPR</th><th>Type</th><th>Recommendation</th><th>Conf</th></tr></thead><tbody>$relatedMprsHtml</tbody></table></div></div>"
    } else { '' }

    [void]$sb.Append("<tr class='dp'><td colspan='7'><div class='dc'>$scopeBox$wfsSection$srsSection$setsSection$relMprsSection$frHtml</div></td></tr>")
}
[void]$sb.Append('</tbody></table></div>')

# WORKFLOWS — derived from parent MPRs (v3.2)
[void]$sb.Append("<h2 id='wfs'>Workflows ($($customWfs.Count)) — supporting context</h2>")
[void]$sb.Append("<p style='font-size:.85rem;color:var(--gray);margin-bottom:.8rem'>Workflows are NOT migrated as independent units in v3.2. Their activities become tasks inside the parent MPR's recommendation (LCW tasks, Logic App actions, Access Package settings). Each row shows where the workflow is used.</p>")
[void]$sb.Append('<input type="text" class="sb" placeholder="Search workflows..." onkeyup="ft(this,''wt'')">')
[void]$sb.Append('<div class="tw"><table id="wt"><thead><tr><th>Name</th><th>Phase Type</th><th>Activities</th><th>Script</th><th>Used By</th><th>Conf</th></tr></thead><tbody>')
foreach ($w in $customWfs) {
    $scr = if ($w.HasEmbeddedScript -eq 'Yes') { '<span class="badge badge-scr">Script</span>' } else { '-' }
    $usedByCount = if ($w.UsageInstances) { @($w.UsageInstances).Count } else { 0 }
    $usedByCell = if ($usedByCount -eq 0) { "<em>orphan</em>" } else { "$usedByCount MPR(s)" }
    [void]$sb.Append("<tr class='clk' data-id='$($w.ComponentId)' onclick='td(this)'><td>$([System.Web.HttpUtility]::HtmlEncode($w.DisplayName))</td><td>$($w.WorkflowType)</td><td>$([System.Web.HttpUtility]::HtmlEncode($w.Activities))</td><td>$scr</td><td>$usedByCell</td><td>$(Badge $w.Confidence)</td></tr>")

    # Detail panel: Usage Instances table + activity breakdown + sync rule refs + FullRec
    $frHtml = Render-FullRec $w.FullRecommendation
    $usageHtml = ''
    if ($w.UsageInstances -and @($w.UsageInstances).Count -gt 0) {
        $rows = ''
        foreach ($ui in $w.UsageInstances) {
            $rows += "<tr><td><a class='cmp-link' data-target='$($ui.MprComponentId)'>$([System.Web.HttpUtility]::HtmlEncode($ui.MprName))</a></td><td><span class='badge badge-act'>$($ui.Phase)</span></td><td>$($ui.Action)</td><td>$([System.Web.HttpUtility]::HtmlEncode($ui.PrincipalSet))</td><td>$([System.Web.HttpUtility]::HtmlEncode($ui.ResourceSet))</td><td>$([System.Web.HttpUtility]::HtmlEncode($ui.Recommendation))</td></tr>"
        }
        $usageHtml = "<h4>Usage Instances (one row per parent MPR)</h4><table class='usage-table'><thead><tr><th>Parent MPR</th><th>Phase</th><th>Action</th><th>Principal</th><th>Resource</th><th>Recommendation (from parent)</th></tr></thead><tbody>$rows</tbody></table>"
    } else {
        $usageHtml = "<p><em>No enabled custom MPR references this workflow. Verify before retiring.</em></p>"
    }
    $srRefHtml = if ($w.SyncRuleRefs) { "<p style='font-size:.82rem'><strong>Sync Rules referenced (from XOML):</strong> $([System.Web.HttpUtility]::HtmlEncode($w.SyncRuleRefs -replace '\|',', '))</p>" } else { '' }
    $attrHtml = if ($w.ReferencedAttributes) { "<p style='font-size:.82rem'><strong>Referenced attributes:</strong> $([System.Web.HttpUtility]::HtmlEncode($w.ReferencedAttributes))</p>" } else { '' }
    [void]$sb.Append("<tr class='dp'><td colspan='6'><div class='dc'>$usageHtml$srRefHtml$attrHtml$frHtml</div></td></tr>")
}
[void]$sb.Append('</tbody></table></div>')

# SETS — derived from parent MPRs (v3.2)
[void]$sb.Append("<h2 id='sets'>Sets ($($customSets.Count)) — supporting context</h2>")
[void]$sb.Append("<p style='font-size:.85rem;color:var(--gray);margin-bottom:.8rem'>Sets are NOT migrated as independent units. Their Entra equivalent (Dynamic Group / AU / static Security Group / dynamic AU) is chosen per parent MPR based on the role the Set plays. Each row shows where the Set is used.</p>")
[void]$sb.Append('<input type="text" class="sb" placeholder="Search sets..." onkeyup="ft(this,''st'')">')
[void]$sb.Append('<div class="tw"><table id="st"><thead><tr><th>Name</th><th>Type</th><th>Filter Attrs</th><th>Used By</th><th>Recommendation</th><th>Conf</th></tr></thead><tbody>')
foreach ($s in $customSets) {
    $usedByCount = if ($s.UsageRoles) { @($s.UsageRoles).Count } else { 0 }
    $usedByCell = if ($usedByCount -eq 0) { "<em>unused</em>" } else { "$usedByCount MPR(s)" }
    [void]$sb.Append("<tr class='clk' data-id='$($s.ComponentId)' onclick='td(this)'><td>$([System.Web.HttpUtility]::HtmlEncode($s.DisplayName))</td><td>$($s.MembershipType)</td><td>$([System.Web.HttpUtility]::HtmlEncode($s.ReferencedAttributes))</td><td>$usedByCell</td><td>$([System.Web.HttpUtility]::HtmlEncode($s.Recommendation))</td><td>$(Badge $s.Confidence)</td></tr>")
    $frHtml = Render-FullRec $s.FullRecommendation
    $usageHtml = ''
    if ($s.UsageRoles -and @($s.UsageRoles).Count -gt 0) {
        $rows = ''
        foreach ($ur in $s.UsageRoles) {
            $rows += "<tr><td><a class='cmp-link' data-target='$($ur.MprComponentId)'>$([System.Web.HttpUtility]::HtmlEncode($ur.MprName))</a></td><td>$($ur.MPRType)</td><td><span class='badge badge-st'>$([System.Web.HttpUtility]::HtmlEncode($ur.Roles))</span></td><td>$($ur.Action)</td><td>$([System.Web.HttpUtility]::HtmlEncode($ur.Recommendation))</td></tr>"
        }
        $usageHtml = "<h4>Usage Roles (one row per parent MPR)</h4><table class='usage-table'><thead><tr><th>Parent MPR</th><th>MPR Type</th><th>Role(s)</th><th>Action</th><th>Recommendation (from parent)</th></tr></thead><tbody>$rows</tbody></table>"
    } else {
        $usageHtml = "<p><em>No MPR references this Set. Candidate for retirement.</em></p>"
    }
    $filterPreview = ''
    if ($s.Filter) {
        $f = ([System.Web.HttpUtility]::HtmlDecode($s.Filter) -replace '<[^>]+>','').Trim()
        $filterPreview = "<p style='font-size:.82rem'><strong>Filter (XPath):</strong> <code>$([System.Web.HttpUtility]::HtmlEncode($f.Substring(0,[Math]::Min(400,$f.Length))))</code></p>"
    }
    [void]$sb.Append("<tr class='dp'><td colspan='6'><div class='dc'>$usageHtml$filterPreview$frHtml</div></td></tr>")
}
[void]$sb.Append('</tbody></table></div>')

# SYNC RULES — expandable with flow rules + category (v3.2)
[void]$sb.Append("<h2 id='srs'>Synchronization Rules ($($syncRules.Count))</h2>")
[void]$sb.Append("<p style='font-size:.85rem;color:var(--gray);margin-bottom:.8rem'>Sync Rules are categorized as MPR-Triggered (migrate with parent), Baseline Fabric (migrate as Entra Connect / provisioning rules), or Unused. Click a row to see the lifecycle behavior, attribute flow rules, and per-flow Entra mapping recommendations.</p>")
[void]$sb.Append('<input type="text" class="sb" placeholder="Search sync rules..." onkeyup="ft(this,''srt'')">')
[void]$sb.Append('<div class="tw"><table id="srt"><thead><tr><th>Name</th><th>Category</th><th>Direction</th><th>System</th><th>Objects</th><th>Flows</th><th>Recommendation</th><th>Conf</th></tr></thead><tbody>')
foreach ($sr in $syncRules) {
    $dirLabel = if ($sr.DirectionLabel) { $sr.DirectionLabel } else { $sr.Direction }
    $catBadge = switch ($sr.SyncRuleCategory) {
        'MPR-Triggered' { '<span class="badge badge-req">MPR-Triggered</span>' }
        'Baseline-Fabric' { '<span class="badge badge-direct">Baseline</span>' }
        'Filter-Based-Outbound' { '<span class="badge badge-partial">Filter-Based</span>' }
        'WF-Triggered' { '<span class="badge badge-review">WF-Triggered</span>' }
        default { '<span class="badge badge-na">Unused</span>' }
    }
    $sysN = if ($sr.ConnectedSystemName) { $sr.ConnectedSystemName } else { 'n/a' }
    $flowCnt = if ($sr.FlowRuleCount) { $sr.FlowRuleCount } else { 0 }
    [void]$sb.Append("<tr class='clk' data-id='$($sr.ComponentId)' onclick='td(this)'><td>$([System.Web.HttpUtility]::HtmlEncode($sr.DisplayName))</td><td>$catBadge</td><td>$dirLabel</td><td>$([System.Web.HttpUtility]::HtmlEncode($sysN))</td><td>$($sr.ConnectedObjectType) &rarr; $($sr.MetaverseObjectType)</td><td>$flowCnt</td><td>$([System.Web.HttpUtility]::HtmlEncode($sr.Recommendation))</td><td>$(Badge $sr.Confidence)</td></tr>")

    # Detail panel: lifecycle + flow rules + triggering MPRs/WFs + FullRec
    $frHtml = Render-FullRec $sr.FullRecommendation

    # Lifecycle table
    $lifecycleRows = @()
    if ($sr.CreatesConnectedSystemObject) { $lifecycleRows += "<tr><td>Creates Connected-System Object</td><td>$($sr.CreatesConnectedSystemObject)</td></tr>" }
    if ($sr.CreatesMetaverseObject)       { $lifecycleRows += "<tr><td>Creates Metaverse Object</td><td>$($sr.CreatesMetaverseObject)</td></tr>" }
    if ($sr.DisconnectsConnectedSystemObject) { $lifecycleRows += "<tr><td>Disconnect → Deprovision CS Object</td><td>$($sr.DisconnectsConnectedSystemObject)</td></tr>" }
    if ($sr.OutboundIsFilterBased)        { $lifecycleRows += "<tr><td>Outbound Is Filter-Based</td><td>$($sr.OutboundIsFilterBased)</td></tr>" }
    if ($sr.RelationshipCriteria)         { $lifecycleRows += "<tr><td>Relationship Criteria (Join Key)</td><td><code style='font-size:.75rem'>$([System.Web.HttpUtility]::HtmlEncode($sr.RelationshipCriteria))</code></td></tr>" }
    if ($sr.ConnectorFilter)              { $lifecycleRows += "<tr><td>Connector Filter (Scope)</td><td><code style='font-size:.75rem'>$([System.Web.HttpUtility]::HtmlEncode($sr.ConnectorFilter))</code></td></tr>" }
    if ($sr.OutboundScopingFilter)        { $lifecycleRows += "<tr><td>Outbound Scoping Filter</td><td><code style='font-size:.75rem'>$([System.Web.HttpUtility]::HtmlEncode($sr.OutboundScopingFilter))</code></td></tr>" }
    $lifecycleHtml = if ($lifecycleRows.Count -gt 0) {
        "<h4>Object Lifecycle Model</h4><table class='usage-table'><thead><tr><th>Property</th><th>Value</th></tr></thead><tbody>$($lifecycleRows -join '')</tbody></table>"
    } else { '' }

    # Triggering MPRs
    $triggerHtml = ''
    if ($sr.TriggeringMprNames) {
        $names = $sr.TriggeringMprNames -split ' \| '
        $rows = ''
        foreach ($n in $names) {
            $mref = $customMprs | Where-Object { $_.DisplayName -eq $n } | Select-Object -First 1
            $link = if ($mref) { "<a class='cmp-link' data-target='$($mref.ComponentId)'>$([System.Web.HttpUtility]::HtmlEncode($n))</a>" } else { [System.Web.HttpUtility]::HtmlEncode($n) }
            $rec = if ($mref) { $mref.Recommendation } else { '' }
            $rows += "<tr><td>$link</td><td>$([System.Web.HttpUtility]::HtmlEncode($rec))</td></tr>"
        }
        $triggerHtml = "<h4>Triggering MPR(s)</h4><table class='usage-table'><thead><tr><th>MPR</th><th>Parent Recommendation</th></tr></thead><tbody>$rows</tbody></table>"
    }

    # Flow rules table — each flow → Entra mapping
    $flowHtml = ''
    if ($sr.FlowRulesWithMapping -and @($sr.FlowRulesWithMapping).Count -gt 0) {
        $rows = ''
        foreach ($f in $sr.FlowRulesWithMapping) {
            $srcCell = [System.Web.HttpUtility]::HtmlEncode($f.Source)
            if ($f.IsExpression -eq $true -or $f.IsExpression -eq 'True') { $srcCell = "<code>$([System.Web.HttpUtility]::HtmlEncode($f.Expression))</code>" }
            $rows += "<tr><td>$srcCell</td><td><strong>$([System.Web.HttpUtility]::HtmlEncode($f.Destination))</strong></td><td class='ftype'>$($f.FlowType)</td><td>$([System.Web.HttpUtility]::HtmlEncode($f.EntraType))</td><td>$([System.Web.HttpUtility]::HtmlEncode($f.EntraFamily))<div class='fnote'>$([System.Web.HttpUtility]::HtmlEncode($f.EntraNote))</div></td></tr>"
        }
        $flowHtml = "<h4>Attribute Flow Rules ($((@($sr.FlowRulesWithMapping)).Count)) — Per-Flow Entra Mapping Recommendation</h4><table class='flow-table'><thead><tr><th>Source (MIM)</th><th>Destination</th><th>Flow Type</th><th>Mapping Type (Entra)</th><th>Entra Mapping Family</th></tr></thead><tbody>$rows</tbody></table>"
    }

    [void]$sb.Append("<tr class='dp'><td colspan='8'><div class='dc'>$lifecycleHtml$triggerHtml$flowHtml$frHtml</div></td></tr>")
}
[void]$sb.Append('</tbody></table></div>')

# MAs
[void]$sb.Append("<h2 id='mas'>Management Agents ($($mas.Count))</h2>")
[void]$sb.Append('<div class="tw"><table><thead><tr><th>Name</th><th>Type</th></tr></thead><tbody>')
foreach ($ma in $mas) { [void]$sb.Append("<tr><td>$([System.Web.HttpUtility]::HtmlEncode($ma.DisplayName))</td><td>$($ma.MAType)</td></tr>") }
[void]$sb.Append('</tbody></table></div>')

# GAPS
$gaps = @()
$gaps += @($customSchemaRows | Where-Object {$_.Confidence -eq 'No Native Equivalent'} | ForEach-Object { [PSCustomObject]@{T='Attr';N="$($_.AttributeName) ($($_.ObjectType))";R=$_.Recommendation;J=$_.Justification} })
$gaps += @($customMprs | Where-Object {$_.Confidence -eq 'No Native Equivalent'} | ForEach-Object { [PSCustomObject]@{T='MPR';N=$_.DisplayName;R=$_.Recommendation;J=$_.Justification} })
[void]$sb.Append("<h2 id='gaps'>Migration Gaps ($($gaps.Count))</h2>")
if ($gaps.Count -gt 0) {
    [void]$sb.Append('<div class="tw"><table><thead><tr><th>Type</th><th>Name</th><th>Recommendation</th><th>Justification</th></tr></thead><tbody>')
    foreach ($g in $gaps) { [void]$sb.Append("<tr><td><span class='badge badge-gap'>$($g.T)</span></td><td>$([System.Web.HttpUtility]::HtmlEncode($g.N))</td><td>$([System.Web.HttpUtility]::HtmlEncode($g.R))</td><td>$([System.Web.HttpUtility]::HtmlEncode($g.J))</td></tr>") }
    [void]$sb.Append('</tbody></table></div>')
} else { [void]$sb.Append('<p style="color:var(--ok)">No gaps detected.</p>') }

# FOOTER + JS
[void]$sb.Append(@"
<hr style="margin:3rem 0 1rem"><p style="color:var(--gray);font-size:.78rem">MIM2EID Analyzer v3.0 | Microsoft Identity CxE | Recommendations are guidance only.</p>
</div>
<script>
function ft(i,t){const f=i.value.toLowerCase(),tb=document.getElementById(t),rows=tb.querySelectorAll('tbody tr');rows.forEach(r=>{if(r.classList.contains('dp')){r.style.display='none';r.classList.remove('open');return}r.style.display=r.textContent.toLowerCase().includes(f)?'':'none'})}
function td(r){const d=r.nextElementSibling;if(d&&d.classList.contains('dp')){if(d.classList.contains('open')){d.style.display='none';d.classList.remove('open')}else{document.querySelectorAll('.dp.open').forEach(p=>{p.style.display='none';p.classList.remove('open')});d.style.display='table-row';d.classList.add('open')}}}
function tc(h){const s=h.parentElement;s.classList.toggle('open')}
function navTo(id){const row=document.querySelector('[data-id="'+id+'"]');if(!row)return;const tw=row.closest('.tw');if(tw)tw.style.maxHeight='none';row.scrollIntoView({behavior:'smooth',block:'center'});setTimeout(()=>{row.style.background='rgba(0,120,212,0.12)';const d=row.nextElementSibling;if(d&&d.classList.contains('dp')&&!d.classList.contains('open')){document.querySelectorAll('.dp.open').forEach(p=>{p.style.display='none';p.classList.remove('open')});d.style.display='table-row';d.classList.add('open')}setTimeout(()=>{row.style.background=''},2000)},300)}
document.addEventListener('click',function(e){const link=e.target.closest('.cmp-link');if(link){e.preventDefault();e.stopPropagation();navTo(link.dataset.target)}})
</script></body></html>
"@)

$reportPath = "$OutputDir\MIM2EID-Migration-Report.html"
[System.IO.File]::WriteAllText($reportPath, $sb.ToString(), [System.Text.Encoding]::UTF8)
$size = [Math]::Round((Get-Item $reportPath).Length / 1KB)
Write-Host "  Report: $reportPath ($size KB)"
Write-Host ""
Write-Host "=== COMPLETE ==="
Start-Process $reportPath
