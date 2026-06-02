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

Write-Host "=== MIM2EID Full Pipeline v3.0 ==="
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
            $connObjType = Get-MimAttr $fragment 'ConnectedObjectType'
            $mvObjType = Get-MimAttr $fragment 'ILMObjectType'
            $precedence = Get-MimAttr $fragment 'Precedence'
            $guid = if ($fragment -match '<ObjectIdentifier>urn:uuid:([^<]+)</ObjectIdentifier>') { $Matches[1] } else { '' }
            if ($dn -and $guid) { $guidToName[$guid] = $dn }
            if ($connSys -match 'urn:uuid:(.+)') { $connSys = $Matches[1] }
            $syncRules.Add([PSCustomObject]@{
                DisplayName=$dn; Direction=$direction; ConnectedSystem=$connSys
                ConnectedObjectType=$connObjType; MetaverseObjectType=$mvObjType
                Precedence=$precedence; ObjectGuid=$guid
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
    param([string]$Title, [string]$Description, [string[]]$Steps, [string[]]$Details, [string]$Template)
    return @{ Title = $Title; Description = $Description; Steps = $Steps; Details = $Details; Template = $Template }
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

# MPR recs
foreach ($m in $customMprs) {
    $rec = ''; $just = ''; $conf = ''; $fullRec = $null
    # Build description of what this MPR does in MIM
    $mprDesc = "Management Policy Rule '$($m.DisplayName)' (Type: $($m.MPRType), Action: $($m.ActionType))."
    $principalSetName = if ($m.PrincipalSet -and $guidToName.ContainsKey(($m.PrincipalSet -replace 'urn:uuid:',''))) { $guidToName[($m.PrincipalSet -replace 'urn:uuid:','')] } else { '' }
    $resourceSetName = if ($m.ResourceCurrentSet -and $guidToName.ContainsKey(($m.ResourceCurrentSet -replace 'urn:uuid:',''))) { $guidToName[($m.ResourceCurrentSet -replace 'urn:uuid:','')] } else { '' }
    if ($principalSetName) { $mprDesc += " Requestors: '$principalSetName'." }
    if ($resourceSetName) { $mprDesc += " Target resources: '$resourceSetName'." }
    if ($m.GrantRight -match 'True') { $mprDesc += " Grants permissions on attributes: $($m.ActionParameters)." }
    if ($m.ActionWorkflows) {
        $wfNames = ($m.ActionWorkflows -split '\|') | ForEach-Object { $g = $_.Trim() -replace 'urn:uuid:',''; if ($guidToName.ContainsKey($g)) { $guidToName[$g] } else { $g.Substring(0,[Math]::Min(8,$g.Length)) } }
        $mprDesc += " Action Workflows: $($wfNames -join ', ')."
    }
    if ($m.AuthorizationWorkflows) {
        $wfNames = ($m.AuthorizationWorkflows -split '\|') | ForEach-Object { $g = $_.Trim() -replace 'urn:uuid:',''; if ($guidToName.ContainsKey($g)) { $guidToName[$g] } else { $g.Substring(0,[Math]::Min(8,$g.Length)) } }
        $mprDesc += " Authorization Workflows: $($wfNames -join ', ')."
    }
    if ($m.Disabled -match 'True') { $mprDesc += " STATUS: DISABLED." }

    if ($m.Disabled -match 'True') {
        $rec = 'Evaluate for retirement'; $just = 'MPR is disabled.'; $conf = 'N/A'
        $fullRec = New-FullRec -Title 'Retire Disabled MPR' -Description $mprDesc -Steps @('1. Verify this MPR has been disabled intentionally and no active processes depend on it.','2. Document the original purpose for audit trail.','3. Remove from MIM configuration during decommission.') -Details @('Disabled MPRs have no equivalent needed in Entra ID.') -Template 'Retire'
    } elseif ($m.MPRType -eq 'Request') {
        $hasActionWf = [bool]$m.ActionWorkflows
        $hasAuthZWf = [bool]$m.AuthorizationWorkflows
        $hasAuthNWf = [bool]$m.AuthenticationWorkflows
        $grants = $m.GrantRight -match 'True'
        if ($grants -and -not $hasActionWf -and -not $hasAuthZWf -and -not $hasAuthNWf) {
            # Resolve the actual set filters for precise scoping guidance
            $resSetCtx = Resolve-SetContext $m.ResourceCurrentSet
            $prinSetCtx = Resolve-SetContext $m.PrincipalSet
            $auScopeRule = if ($resSetCtx -and $resSetCtx.Attributes) { "Dynamic AU membership rule based on: $($resSetCtx.Attributes). Example: (user.$($resSetCtx.Attributes.Split(',')[0].Trim()) -eq ""value"")." } elseif ($resSetCtx -and $resSetCtx.Filter) { "Translate Set filter to AU dynamic rule: $($resSetCtx.FilterReadable.Substring(0,[Math]::Min(100,$resSetCtx.FilterReadable.Length)))" } else { '' }
            $rec = 'Entra Portal + Administrative Units for scoped permissions'
            $just = "Grants $($m.ActionParameters) to '$principalSetName' on '$resourceSetName'. Use AU-scoped roles."
            $conf = 'Partial Equivalent'
            $fullRec = New-FullRec -Title 'Configure Administrative Units + Scoped Roles' -Description $mprDesc -Steps @(
                "1. CURRENT STATE: Requestors in '$principalSetName' can $($m.ActionType) attributes [$($m.ActionParameters)] on resources in '$resourceSetName'.",
                "2. CREATE ADMINISTRATIVE UNIT: Name it to match the resource scope '$resourceSetName'.",
                $(if($auScopeRule) { "   - $auScopeRule" } else { "   - Populate with users/groups matching '$resourceSetName'." }),
                $(if($resSetCtx -and $resSetCtx.MembershipType -eq 'Criteria') { "   - Use Dynamic membership (the original Set is criteria-based)." } else { "   - Use Assigned membership (the original Set is manual/static)." }),
                "3. ASSIGN SCOPED ROLES at AU level:",
                "   - Role: User Administrator or Groups Administrator (scoped to the AU).",
                "   - Assignees: Members of '$principalSetName'$(if($prinSetCtx -and $prinSetCtx.Filter) { " (Set filter: $($prinSetCtx.FilterReadable.Substring(0,[Math]::Min(80,$prinSetCtx.FilterReadable.Length))))" } else { '' }).",
                "4. ATTRIBUTE PERMISSIONS: The MPR grants access to: $($m.ActionParameters).",
                '   - For standard Entra properties: the scoped role provides CRUD access within the AU.',
                '   - For custom attributes: use Custom Security Attributes with Attribute Assignment Administrator role scoped to the AU.',
                '5. For group self-service scenarios: enable MyGroups portal and Group Management policy (owners manage their own group members).'
            ) -Details @(
                "Resource Set: '$resourceSetName'$(if($resSetCtx -and $resSetCtx.Filter) { " — Filter: $($resSetCtx.FilterReadable)" } else { '' }).",
                "Principal Set: '$principalSetName'$(if($prinSetCtx -and $prinSetCtx.Filter) { " — Filter: $($prinSetCtx.FilterReadable)" } else { '' }).",
                "Granted attributes: $($m.ActionParameters). Action type: $($m.ActionType).",
                'AU dynamic membership rules support user.department, user.companyName, user.country, extension attributes, etc.',
                'If the source of authority for groups is on-premises AD, plan to flip to Entra cloud mastery before enabling self-service.'
            ) -Template 'AU'
        } elseif ($hasActionWf) {
            $wfGuids = ($m.ActionWorkflows -split '\|') | ForEach-Object { $_.Trim() -replace 'urn:uuid:','' }
            $hasSR = $false; $srWfName = ''; $wfActivities = @()
            foreach ($wg in $wfGuids) {
                $wfObj = $customWfs | Where-Object { $_.ObjectGuid -eq $wg } | Select-Object -First 1
                if ($wfObj) {
                    $wfActivities += $wfObj.Activities
                    if ($wfObj.HasSyncRuleScope -eq 'Yes') { $hasSR = $true; $srWfName = $wfObj.DisplayName }
                }
            }
            $wfActivitiesSummary = ($wfActivities | Where-Object {$_}) -join ', '
            # Check if this MPR targets custom object types (not User/Group)
            $targetObjType = ''
            if ($resourceSetName -and $resourceSetName -notmatch 'Person|User|Group|All') { $targetObjType = $resourceSetName }
            
            if ($targetObjType -and $m.ActionType -match 'Create|Modify|Delete') {
                # Custom object CRUD from Request MPR → custom external UI
                $rec = 'Custom External UI (Power Apps / Web App) + External Repository'
                $just = "Request MPR manages custom objects ('$targetObjType'). Requires custom UI for CRUD operations."
                $conf = 'No Native Equivalent'
                $fullRec = New-FullRec -Title 'Build Custom UI for External Object Management' -Description $mprDesc -Steps @(
                    "1. This MPR allows requestors ('$principalSetName') to $($m.ActionType) custom objects in '$targetObjType' via MIM Portal.",
                    '2. Since Entra ID does not support custom object types, build a custom user interface:',
                    '   - Option A: Power Apps canvas app connected to Dataverse or Azure SQL.',
                    '   - Option B: Custom web application (React/Blazor) with Azure AD authentication.',
                    '3. Store the custom object data in an external repository (Cosmos DB, Azure SQL, or Dataverse).',
                    '4. Implement RBAC in the custom UI to replicate the MIM permission model (who can create/update/delete).',
                    '5. If approval was needed, integrate with Power Automate Approvals or Access Package request flows.',
                    '6. For audit trail, implement logging to Azure Monitor or Log Analytics.'
                ) -Details @(
                    'Power Apps + Dataverse provides the fastest path for CRUD forms with built-in RBAC.',
                    'If workflows triggered provisioning to other systems, add Power Automate flows behind the UI.',
                    'Consider using Entitlement Management catalogs to organize access to the custom application.'
                ) -Template 'CustomUI'
            } elseif ($hasSR) {
                $rec = 'Lifecycle Workflow + Access Package (provisioning)'
                $just = 'WF adds Sync Rule to scope. Map to LCW + Access Package assignment.'
                $conf = 'Partial Equivalent'
                $actionType = $m.ActionType
                $lcwTemplate = switch -Regex ($actionType) { 'Create|Add' { 'Joiner' } 'Delete|Remove' { 'Leaver' } default { 'Mover' } }
                # Resolve the Sync Rule details from the workflow
                $srDetails = @()
                foreach ($wg in $wfGuids) {
                    $wfObj = $customWfs | Where-Object { $_.ObjectGuid -eq $wg } | Select-Object -First 1
                    if ($wfObj -and $wfObj.HasSyncRuleScope -eq 'Yes') {
                        $srCtx = Resolve-SyncRuleContext $wfObj
                        if ($srCtx) { $srDetails += $srCtx }
                    }
                }
                $srContextText = if ($srDetails.Count -gt 0) {
                    ($srDetails | ForEach-Object { "SR '$($_.Name)' provisions $($_.Direction) to '$($_.ConnectedSystem)' (object type: $($_.ConnectedObjectType))" }) -join '; '
                } else { "Sync Rule '$srWfName' (details not resolved)" }
                # Resolve the resource set filter to suggest execution condition
                $resSetCtx = Resolve-SetContext $m.ResourceCurrentSet
                $executionCondition = if ($resSetCtx -and $resSetCtx.Attributes) {
                    "Execution condition from resource Set '$($resSetCtx.Name)' (filter attributes: $($resSetCtx.Attributes)). Translate to LCW scope rule, e.g.: (user.$($resSetCtx.Attributes.Split(',')[0].Trim()) -eq ""value"")."
                } elseif ($resSetCtx -and $resSetCtx.Filter) {
                    "Execution condition from Set '$($resSetCtx.Name)' filter: $($resSetCtx.FilterReadable.Substring(0,[Math]::Min(120,$resSetCtx.FilterReadable.Length)))."
                } else { "Scope to users matching the original resource Set '$resourceSetName'." }
                $fullRec = New-FullRec -Title "Configure Lifecycle Workflow ($lcwTemplate) + Access Package" -Description $mprDesc -Steps @(
                    "1. CURRENT STATE: Requestors in '$principalSetName' trigger $actionType on resources in '$resourceSetName'. Workflow '$srWfName' adds Sync Rule(s) to user scope, causing provisioning.",
                    "2. PROVISIONING TARGET: $srContextText",
                    "3. CREATE ACCESS PACKAGE: In Entra ID Governance > Entitlement Management, create an Access Package containing the target app/resource that the Sync Rule was provisioning to (see target above).",
                    "4. CREATE LIFECYCLE WORKFLOW ($lcwTemplate template):",
                    "   - Trigger: For Joiner use 'employeeHireDate'. For Leaver use 'employeeLeaveDateTime'. For Mover use attribute change.",
                    "   - $executionCondition",
                    '   - Task: "Request user access package assignment" (accessPackageId = the package from step 3).',
                    "5. ACCESS PACKAGE POLICY: Configure auto-assignment policy with rule matching the resource Set criteria (attributes: $($resSetCtx.Attributes)).",
                    '6. ADDITIONAL TASKS: Generate TAP (for Joiner), Send welcome email, Add to security group, Enable user account.'
                ) -Details @(
                    "Original Sync Rule provisioning: $srContextText",
                    $(if($resSetCtx -and $resSetCtx.Filter) { "Resource Set filter (for auto-assignment rule): $($resSetCtx.FilterReadable)" } else { '' }),
                    "Principal Set (requestors): '$principalSetName'. Action: $actionType. Attributes: $($m.ActionParameters).",
                    'Access Package auto-assignment policies evaluate dynamic rules every 24h and auto-assign/remove access.'
                ) -Template 'LCW-AP'
            } else {
                $rec = 'Lifecycle Workflow with custom task extension'
                $just = "Action WF performs: $wfActivitiesSummary. Map to LCW tasks."
                $conf = 'Partial Equivalent'
                $actionType = $m.ActionType
                $lcwTemplate = switch -Regex ($actionType) { 'Create|Add' { 'Joiner' } 'Delete|Remove' { 'Leaver' } default { 'Mover' } }
                # Resolve scope from resource set
                $resSetCtx = Resolve-SetContext $m.ResourceCurrentSet
                $scopeText = if ($resSetCtx -and $resSetCtx.Filter) {
                    "Scope (from Set '$($resSetCtx.Name)'): $($resSetCtx.FilterReadable.Substring(0,[Math]::Min(150,$resSetCtx.FilterReadable.Length)))"
                } elseif ($resourceSetName) { "Target scope: '$resourceSetName'" } else { '' }
                $triggerText = switch -Regex ($actionType) {
                    'Create|Add' { "Trigger: employeeHireDate-based (Joiner). Fires when new user matching scope is created." }
                    'Delete|Remove' { "Trigger: employeeLeaveDateTime-based (Leaver). Fires on last working day." }
                    default { "Trigger: Attribute change event. Use execution condition to scope to users in '$resourceSetName'." }
                }
                $fullRec = New-FullRec -Title "Configure Lifecycle Workflow ($lcwTemplate) with Custom Task Extension" -Description $mprDesc -Steps @(
                    "1. CURRENT STATE: MPR '$($m.DisplayName)' — Requestors: '$principalSetName', Target: '$resourceSetName', Action: $actionType. $scopeText",
                    "2. $triggerText",
                    "3. The linked workflow(s) perform: $wfActivitiesSummary. Map each activity to a LCW task:",
                    '   - UpdateResources → LCW custom task extension (Logic App with Graph API PATCH)',
                    '   - SendEmailNotification → LCW built-in "Send email" task',
                    '   - FunctionActivity → LCW custom task extension (Logic App implementing the function logic)',
                    '   - CreateResource → LCW "Request access package assignment" or custom task extension',
                    '4. For each custom task extension, create a Logic App: HTTP trigger > business logic > HTTP response.',
                    '5. Register Logic Apps as Custom Task Extensions in Entra ID Governance > Lifecycle Workflows.',
                    $(if($m.ActionParameters){"6. ATTRIBUTES AFFECTED: $($m.ActionParameters). Ensure Logic App PATCH calls include these properties."}else{'6. Test the full chain: LCW trigger > task execution > verify outcome.'})
                ) -Details @(
                    "Requestor scope: '$principalSetName'. Resource scope: '$resourceSetName'. Action type: $actionType.",
                    $(if($resSetCtx -and $resSetCtx.Filter) { "Resource Set filter: $($resSetCtx.FilterReadable)" } else { '' }),
                    'Built-in LCW tasks: Send email, Generate TAP, Add/Remove user from groups, Enable/Disable account, Delete user, Run custom task extension.',
                    "Workflow activities: $wfActivitiesSummary. Attributes: $($m.ActionParameters)."
                ) -Template 'LCW'
            }
        } elseif ($hasAuthZWf) {
            $rec = 'Entitlement Management / Access Packages with approval'
            $just = 'Authorization WF = approval. Map to Access Package approval policies.'
            $conf = 'Direct Equivalent'
            # Resolve sets for precise configuration
            $resSetCtx = Resolve-SetContext $m.ResourceCurrentSet
            $prinSetCtx = Resolve-SetContext $m.PrincipalSet
            $authzWfNames = ($m.AuthorizationWorkflows -split '\|') | ForEach-Object { $g = $_.Trim() -replace 'urn:uuid:',''; if ($guidToName.ContainsKey($g)) { $guidToName[$g] } else { $g.Substring(0,[Math]::Min(8,$g.Length)) } }
            $requestorScope = if ($prinSetCtx -and $prinSetCtx.Filter) { "Requestors: '$principalSetName' (filter: $($prinSetCtx.FilterReadable.Substring(0,[Math]::Min(100,$prinSetCtx.FilterReadable.Length)))). Map to 'Specific users/groups' in AP policy." } elseif ($principalSetName -match 'All') { "Requestors: '$principalSetName' — map to 'All members' in AP policy." } else { "Requestors: '$principalSetName'. Map to corresponding Entra group in AP requestor scope." }
            $fullRec = New-FullRec -Title 'Configure Access Package with Approval Policy' -Description $mprDesc -Steps @(
                "1. CURRENT STATE: Requestors in '$principalSetName' request $($m.ActionType) on '$resourceSetName'. Approval by: $($authzWfNames -join ', ').",
                '2. CREATE ACCESS PACKAGE in Entra ID Governance > Entitlement Management:',
                "   - Resource roles: Groups, apps, or SharePoint sites matching '$resourceSetName'$(if($resSetCtx -and $resSetCtx.Filter) { " (filter: $($resSetCtx.FilterReadable.Substring(0,[Math]::Min(80,$resSetCtx.FilterReadable.Length))))" } else { '' }).",
                '3. CREATE ASSIGNMENT POLICY with approval:',
                "   - Stage 1 approver: $(($authzWfNames | ForEach-Object { $_ }) -join ', '). If these WFs use ManagerApproval, set approver to 'Requestor''s manager'. If they use specific users/groups, set those as the AP approver.",
                '   - Stage 2 (optional): Escalation approver or secondary approval.',
                '   - Requestor justification: Required (mirrors MIM reason field).',
                '   - Request expiration: Set to match MIM timeout (default 14 days).',
                "4. REQUESTOR SCOPE: $requestorScope",
                "5. ACCESS REVIEWS: Enable periodic review (quarterly) with auto-removal on denial. Reviewers: resource owners or managers.",
                '6. LIFECYCLE: Set expiration for time-bound access if the MIM grant was temporary.'
            ) -Details @(
                "Authorization workflow(s): $($authzWfNames -join ', '). These contain the approval logic to replicate.",
                "Resource Set: '$resourceSetName'$(if($resSetCtx -and $resSetCtx.Filter) { " — Filter: $($resSetCtx.FilterReadable)" } else { '' }).",
                "Principal Set: '$principalSetName'$(if($prinSetCtx -and $prinSetCtx.Filter) { " — Filter: $($prinSetCtx.FilterReadable)" } else { '' }).",
                "Granted attributes/action: $($m.ActionType) — $($m.ActionParameters).",
                'Multi-stage approval: Stage 1 = resource owner, Stage 2 = manager or security team.',
                'Auto-assignment policies can replace Set Transition MPRs that auto-granted access based on attributes.'
            ) -Template 'AP'
        } elseif ($hasAuthNWf) {
            $rec = 'Conditional Access + Authentication Methods'
            $just = 'Authentication gate maps to Entra MFA/SSPR policies.'
            $conf = 'Direct Equivalent'
            # Resolve authentication WF names
            $authNWfNames = @()
            if ($m.AuthenticationWorkflows) {
                $authNWfNames = ($m.AuthenticationWorkflows -split '\|') | ForEach-Object { $g = $_.Trim() -replace 'urn:uuid:',''; if ($guidToName.ContainsKey($g)) { $guidToName[$g] } else { $g.Substring(0,[Math]::Min(8,$g.Length)) } }
            }
            $prinSetCtx = Resolve-SetContext $m.PrincipalSet
            $prinScopeText = if ($prinSetCtx -and $prinSetCtx.FilterReadable) { "users matching '$principalSetName' (filter: $($prinSetCtx.FilterReadable.Substring(0,[Math]::Min(120,$prinSetCtx.FilterReadable.Length))))" } else { "users in '$principalSetName'" }
            $fullRec = New-FullRec -Title 'Configure Conditional Access Policy' -Description $mprDesc -Steps @(
                "1. CURRENT STATE: MPR '$($m.DisplayName)' requires authentication gate ($($authNWfNames -join ', ')) for $prinScopeText when performing $($m.ActionType) on '$resourceSetName'.",
                "2. CREATE CONDITIONAL ACCESS POLICY targeting: $prinScopeText.",
                "3. CONDITIONS: Apply when accessing resources matching '$resourceSetName' (action: $($m.ActionType) on $($m.ActionParameters)).",
                "4. GRANT CONTROLS: Require MFA or authentication strength. The authentication WF(s) '$($authNWfNames -join ', ')' define the required challenge — map to phishing-resistant MFA if strong auth was required, or standard MFA for basic gates.",
                '5. AUTHENTICATION METHODS POLICY: Configure allowed methods (FIDO2, Microsoft Authenticator, phone) under Entra ID > Protection > Authentication methods.',
                "6. $(if($m.ActionType -match 'Password|Reset'){"For password reset gates: Configure SSPR under Entra ID > Protection > Password reset. Set required methods to match the original gate strength from '$($authNWfNames -join ', ')'."}else{"For non-password operations: The CA policy + auth strength replaces the MIM auth gate."})"
            ) -Details @(
                "Authentication workflows: $($authNWfNames -join ', '). These define the challenge level.",
                "Principal scope: $prinScopeText.",
                'Authentication Strengths allow requiring specific MFA methods (e.g., phishing-resistant only).',
                'Named locations can replace network-based MIM authentication gates.'
            ) -Template 'CA'
        } else {
            $rec = 'Review needed'
            $just = 'No workflows or grant. May be read-only or legacy.'
            $conf = 'Review'
            $fullRec = New-FullRec -Title 'Manual Review Required' -Description $mprDesc -Steps @("1. MPR '$($m.DisplayName)' has no grants, no workflows, and no clear equivalent pattern.",'2. This may be a read-only policy, a legacy rule, or an MPR that controlled implicit read permissions.','3. Entra ID handles read permissions differently — most directory reads are controlled by tenant-wide settings under Entra ID > User settings.') -Details @("MPR action type: $($m.ActionType). Action params: $($m.ActionParameters). Principal: '$principalSetName'. Resource: '$resourceSetName'. This MPR may be safe to retire if it only controlled read access.") -Template 'Review'
        }
    } else {
        # Set Transition MPR — resolve the resource set's actual filter for context
        $resSetCtx = Resolve-SetContext $m.ResourceCurrentSet
        # Fallback name from guidToName if Resolve-SetContext returned null (built-in set)
        $transSetName = if ($resSetCtx) { $resSetCtx.Name } else {
            $rg = ($m.ResourceCurrentSet -replace 'urn:uuid:','').Trim()
            if ($rg -and $guidToName.ContainsKey($rg)) { $guidToName[$rg] } else { '(unknown set)' }
        }
        $setFilterInfo = if ($resSetCtx -and $resSetCtx.Filter) { "The transition Set '$transSetName' uses filter: $($resSetCtx.FilterReadable). Membership type: $($resSetCtx.MembershipType)." } elseif ($resSetCtx) { "The transition Set '$transSetName' (Membership: $($resSetCtx.MembershipType))." } else { "Transition Set: '$transSetName'." }
        $triggerAttrs = if ($resSetCtx -and $resSetCtx.Attributes) { $resSetCtx.Attributes } else { '' }
        $hasActionWf = [bool]$m.ActionWorkflows
        if ($hasActionWf) {
            $rec = 'Lifecycle Workflow (event-driven)'
            $conf = 'Partial Equivalent'
            $wfGuids = ($m.ActionWorkflows -split '\|') | ForEach-Object { $_.Trim() -replace 'urn:uuid:','' }
            $wfActivities = @(); $wfNames = @(); $wfSyncRules = @()
            foreach ($wg in $wfGuids) {
                $wfObj = $customWfs | Where-Object { $_.ObjectGuid -eq $wg } | Select-Object -First 1
                if ($wfObj) { 
                    $wfActivities += $wfObj.Activities; $wfNames += $wfObj.DisplayName
                    $srCtx = Resolve-SyncRuleContext $wfObj
                    if ($srCtx) { $wfSyncRules += $srCtx }
                }
            }
            $wfActivitiesSummary = ($wfActivities | Where-Object {$_}) -join ', '
            $just = "Set transition triggers WF(s): $($wfNames -join ', '). Activities: $wfActivitiesSummary."
            # Determine the specific LCW trigger based on set filter attributes
            $triggerGuidance = if ($triggerAttrs) {
                "The Set filter uses attribute(s): $triggerAttrs. Create a LCW with trigger condition on these attribute(s). Example: if filter uses 'Department', set LCW trigger to `(user.department -eq ""TargetValue"")`."
            } else {
                "The Set membership type is '$($resSetCtx.MembershipType)'. For criteria-based sets, translate the XPath filter to a LCW execution condition."
            }
            # Build Sync Rule context if available
            $srSteps = @()
            if ($wfSyncRules.Count -gt 0) {
                foreach ($sr in $wfSyncRules) {
                    $srSteps += "   - Sync Rule '$($sr.Name)': Provisions $($sr.Direction) to '$($sr.ConnectedSystem)' ($($sr.ConnectedObjectType) -> $($sr.MetaverseObjectType)). Replace with Access Package granting the equivalent app role."
                }
            }
            $fullRec = New-FullRec -Title 'Configure Event-Driven Lifecycle Workflow (Mover)' -Description "$mprDesc $setFilterInfo" -Steps (@(
                "1. CURRENT STATE: This Set Transition MPR fires when users enter/leave the Set '$transSetName'. $setFilterInfo",
                "2. TRIGGER: $triggerGuidance",
                '3. Create a Lifecycle Workflow using the Mover template:',
                "   - Execution condition: Translate the Set filter to Entra expression (attributes: $triggerAttrs).",
                '   - Category: Mover (fires on attribute change matching the execution condition).',
                "4. TASKS (from linked workflow(s) '$($wfNames -join "', '")'):"
            ) + $(if($srSteps.Count -gt 0) { $srSteps } else { @("   - Activities: $wfActivitiesSummary — map each to corresponding LCW task (UpdateResources->Graph PATCH, SendEmail->Email task, etc.)") }) + @(
                '5. If the workflow performs provisioning (AddToSyncRuleScope), add task: "Request user access package assignment" pointing to an Access Package containing the target app.',
                '6. Register any custom Logic App tasks as Custom Task Extensions in Entra ID Governance > Lifecycle Workflows > Custom task extensions.'
            )) -Details @(
                "Set filter (for reference): $(if($resSetCtx){$resSetCtx.FilterReadable}else{'(built-in set — no custom filter)'})",
                'LCW Mover template supports attribute-based triggers: department, jobTitle, companyName, or any synced extension attribute.',
                "Linked workflow activities: $wfActivitiesSummary",
                'If the transition set uses attributes not available as LCW triggers, use a Dynamic Group + Logic App combination: Dynamic Group evaluates the filter, Logic App monitors membership changes via delta query.'
            ) -Template 'LCW'
        } else {
            # Set Transition with NO workflows — scope-only (auto-grant/revoke based on set membership)
            $rec = 'Dynamic Group or Administrative Unit'
            $conf = 'Direct Equivalent'
            $just = if ($resSetCtx -and $resSetCtx.Filter) { "Set filter: $($resSetCtx.FilterReadable.Substring(0,[Math]::Min(80,$resSetCtx.FilterReadable.Length))). Translate to dynamic group rule." } else { "Set '$transSetName' membership translates to dynamic group." }
            $filterTranslation = if ($triggerAttrs) { "The Set uses attributes: $triggerAttrs. Translate each to the Entra dynamic rule equivalent (e.g., Department -> user.department, AccountName -> user.onPremisesSamAccountName)." } else { 'Translate the XPath filter to dynamic group membership rule syntax.' }
            $fullRec = New-FullRec -Title 'Replace with Dynamic Security Group' -Description "$mprDesc $setFilterInfo" -Steps @(
                "1. CURRENT STATE: Set Transition MPR with no workflows — membership in '$transSetName' acts as a scope gate. $setFilterInfo",
                "2. FILTER TRANSLATION: $filterTranslation",
                '3. Create a Dynamic Security Group in Entra ID:',
                "   - Rule syntax: Translate the XPath filter (attributes: $triggerAttrs) to dynamic membership rule.",
                '   - Example: /Person[Department="Sales" and EmployeeType="FTE"] becomes (user.department -eq "Sales") -and (user.employeeType -eq "FTE")',
                '4. If this Set was used to scope admin operations, create a Dynamic Administrative Unit instead.',
                '5. Assign any downstream access or roles to the Dynamic Group (replaces the implicit scope grant).'
            ) -Details @(
                "Original Set filter: $(if($resSetCtx){$resSetCtx.FilterReadable}else{'(built-in set — no custom filter)'})",
                "Attributes used: $(if($triggerAttrs){$triggerAttrs}else{'(none — built-in set)'})",
                'Dynamic groups re-evaluate every ~24 hours or on user attribute changes.',
                'For Administrative Units: use the same dynamic rule, then assign scoped roles to admins at the AU level.'
            ) -Template 'DynGroup'
        }
    }
    $m | Add-Member -NotePropertyName Recommendation -NotePropertyValue $rec -Force
    $m | Add-Member -NotePropertyName Justification -NotePropertyValue $just -Force
    $m | Add-Member -NotePropertyName Confidence -NotePropertyValue $conf -Force
    $m | Add-Member -NotePropertyName FullRec -NotePropertyValue $fullRec -Force
}

# Workflow recs
foreach ($w in $customWfs) {
    $rec = ''; $just = ''; $conf = ''; $fullRec = $null
    # Build description of what this workflow does
    $wfDesc = "Workflow '$($w.DisplayName)' (Phase: $($w.WorkflowType)). Activities: $($w.Activities)."
    if ($w.ReferencedAttributes) { $wfDesc += " Attributes referenced: $($w.ReferencedAttributes)." }
    if ($w.HasEmbeddedScript -eq 'Yes') { $wfDesc += " Contains embedded PowerShell script." }
    if ($w.HasSyncRuleScope -eq 'Yes') { $wfDesc += " Adds Synchronization Rule(s) to user scope (triggers provisioning)." }
    # Determine target object type from related MPRs
    $relatedMprs = $customMprs | Where-Object { $_.ActionWorkflows -match $w.ObjectGuid -or $_.AuthorizationWorkflows -match $w.ObjectGuid }
    $triggeredByRequestMpr = $relatedMprs | Where-Object { $_.MPRType -eq 'Request' } | Select-Object -First 1
    $targetObjectContext = ''
    if ($triggeredByRequestMpr) {
        $resSet = $triggeredByRequestMpr.ResourceCurrentSet
        if ($resSet) {
            $resSetGuid = $resSet -replace 'urn:uuid:',''
            $resSetName = if ($guidToName.ContainsKey($resSetGuid)) { $guidToName[$resSetGuid] } else { '' }
            if ($resSetName -and $resSetName -notmatch 'Person|User|Group|All People|All Groups') {
                $targetObjectContext = $resSetName
            }
        }
        $wfDesc += " Triggered by Request MPR: '$($triggeredByRequestMpr.DisplayName)' (Action: $($triggeredByRequestMpr.ActionType))."
    }

    if ($w.HasSyncRuleScope -eq 'Yes') {
        $rec = 'Lifecycle Workflow + Access Package task'
        $just = 'Adds SR to scope = provisioning. Use LCW to assign Access Package.'
        $conf = 'Partial Equivalent'
        # Resolve Sync Rule details
        $srCtx = Resolve-SyncRuleContext $w
        $srContextText = if ($srCtx.Count -gt 0) {
            ($srCtx | ForEach-Object { "SR '$($_.Name)' → $($_.Direction) to '$($_.ConnectedSystem)' ($($_.ConnectedObjectType))" }) -join '; '
        } else { 'Sync Rule details not resolved from XOML.' }
        # Resolve parent MPR context for trigger info
        $parentMprContext = ''
        $executionScope = ''
        if ($triggeredByRequestMpr) {
            $parentMprContext = "Triggered by MPR '$($triggeredByRequestMpr.DisplayName)' (Action: $($triggeredByRequestMpr.ActionType))."
            $resSetCtx = Resolve-SetContext $triggeredByRequestMpr.ResourceCurrentSet
            if ($resSetCtx -and $resSetCtx.Filter) {
                $executionScope = "Execution scope from Set '$($resSetCtx.Name)': $($resSetCtx.FilterReadable.Substring(0,[Math]::Min(150,$resSetCtx.FilterReadable.Length))). Attributes: $($resSetCtx.Attributes)."
            }
        }
        $lcwTemplate = if ($triggeredByRequestMpr) { switch -Regex ($triggeredByRequestMpr.ActionType) { 'Create|Add' { 'Joiner' } 'Delete|Remove' { 'Leaver' } default { 'Mover' } } } else { 'Mover' }
        $fullRec = New-FullRec -Title "LCW ($lcwTemplate) Task: Request Access Package Assignment" -Description $wfDesc -Steps @(
            "1. CURRENT STATE: This workflow adds Sync Rule(s) to user scope, triggering provisioning: $srContextText",
            "2. PARENT MPR: $parentMprContext",
            $(if($executionScope) { "3. SCOPE: $executionScope" } else { "3. SCOPE: $(if($triggeredByRequestMpr){"From MPR '$($triggeredByRequestMpr.DisplayName)' — resource set could not be resolved. Action type: $($triggeredByRequestMpr.ActionType), Action params: $($triggeredByRequestMpr.ActionParameters)."}else{'No parent MPR found. Define LCW execution condition based on target user population.'})" }),
            "4. CREATE ACCESS PACKAGE: In Entra Entitlement Management, create a package containing the app/resource that '$($srCtx | Select-Object -First 1 | ForEach-Object { $_.ConnectedSystem })' represents.",
            "5. CONFIGURE LCW ($lcwTemplate template):",
            "   - Add task: 'Request user access package assignment' (accessPackageId = package from step 4).",
            "   - Trigger: $(switch ($lcwTemplate) { 'Joiner' { 'employeeHireDate-based' } 'Leaver' { 'employeeLeaveDateTime-based' } default { 'Attribute change matching the Set filter' } }).",
            $(if($resSetCtx -and $resSetCtx.Attributes) { "   - Execution condition: Based on $($resSetCtx.Attributes) from the scope filter." } else { '   - Execution condition: Scope to target user population.' }),
            '6. PROVISIONING CONFIG: Map Sync Rule attribute flows to Enterprise App provisioning attribute mappings in Entra.'
        ) -Details @(
            "Sync Rule provisioning targets: $srContextText",
            $(if($executionScope) { "Scope filter: $executionScope" } else { '' }),
            "Parent MPR: $parentMprContext",
            'Auto-assignment policy on the Access Package can replace the event-triggered pattern entirely (evaluates dynamic rules and auto-assigns/removes).',
            'If the Sync Rule had complex transformation logic in its attribute flows, configure expression-based attribute mappings in the Enterprise App provisioning settings.'
        ) -Template 'LCW-AP'
    } elseif ($w.Activities -match 'RunPowerShellScript') {
        $rec = 'Lifecycle Workflow with custom task extension (Logic App + Azure Automation)'
        $just = 'Embedded script. Replace with LCW custom task backed by Logic App calling Azure Automation.'
        $conf = 'Partial Equivalent'
        $externalTarget = if ($targetObjectContext) { "NOTE: This workflow targets non-standard objects ('$targetObjectContext'). The Logic App must perform operations against an external repository (Cosmos DB, Azure SQL, or third-party API), NOT against Entra ID Graph API." } else { '' }
        # Build script analysis steps if script bodies were extracted
        $scriptAnalysisSteps = @()
        $scriptAnalysisDetails = @()
        if ($w.EmbeddedScripts -and $w.EmbeddedScripts.Count -gt 0) {
            $scriptIdx = 0
            foreach ($scriptInfo in $w.EmbeddedScripts) {
                $scriptIdx++
                $prefix = if ($w.EmbeddedScripts.Count -gt 1) { "Script $scriptIdx`: " } else { '' }
                if ($scriptInfo.Summary -and $scriptInfo.Summary -ne 'Unrecognized command patterns') {
                    $scriptAnalysisSteps += "1. ${prefix}Detected behavior suggests this script: $($scriptInfo.Summary). Review the original script to confirm exact operations and business rules."
                    # Generate specific replacement guidance per detected category
                    foreach ($cat in $scriptInfo.Categories.Keys) {
                        $cmds = ($scriptInfo.Categories[$cat] | Where-Object { $_ } | Select-Object -Unique) -join ', '
                        switch ($cat) {
                            'Active Directory' { $scriptAnalysisDetails += "${prefix}AD operations ($cmds): Replace with Entra Connect Cloud Sync writeback, or if real-time needed, Logic App calling on-premises Data Gateway with AD connector." }
                            'AD Group Management' { $scriptAnalysisDetails += "${prefix}AD Group operations ($cmds): Replace with LCW built-in tasks 'Add user to group'/'Remove user from group', or Graph API group member endpoints for cloud groups." }
                            'Exchange' { $scriptAnalysisDetails += "${prefix}Exchange operations ($cmds): Replace with Logic App using Exchange Online Management connector, or Graph API /users/{id}/mailboxSettings." }
                            'Microsoft Graph' { $scriptAnalysisDetails += "${prefix}Graph operations ($cmds): These can likely run directly in a Logic App using HTTP actions against Graph API (no Automation needed)." }
                            'Azure AD (legacy)' { $scriptAnalysisDetails += "${prefix}AzureAD module ($cmds): Replace with Microsoft Graph SDK equivalents (Connect-MgGraph, Update-MgUser, etc.)." }
                            'MSOnline (legacy)' { $scriptAnalysisDetails += "${prefix}MSOnline module ($cmds): Replace with Microsoft Graph SDK equivalents — MSOnline is deprecated." }
                            'REST API' { $scriptAnalysisDetails += "${prefix}REST API calls ($cmds): Move directly to Logic App HTTP actions — ideal fit for serverless orchestration." }
                            'SQL Database' { $scriptAnalysisDetails += "${prefix}SQL operations ($cmds): Replace with Logic App SQL Server connector or Azure Function with SQL bindings." }
                            'Email/SMTP' { $scriptAnalysisDetails += "${prefix}Email operations ($cmds): Replace with LCW built-in 'Send email' task or Logic App Office 365 Outlook connector." }
                            'File I/O' { $scriptAnalysisDetails += "${prefix}File I/O ($cmds): Replace with Logic App Azure Blob Storage connector or SharePoint connector." }
                            'FIM/MIM Self-Reference' { $scriptAnalysisDetails += "${prefix}FIM/MIM self-referencing operations ($cmds): These managed MIM objects — replace with Graph API calls to manage Entra ID objects directly." }
                            'LDAP/DirectoryServices' { $scriptAnalysisDetails += "${prefix}LDAP operations ($cmds): Replace with Graph API for cloud directory, or Logic App with on-premises Data Gateway for legacy LDAP." }
                        }
                    }
                } else {
                    $scriptAnalysisSteps += "1. ${prefix}Script detected but command patterns could not be automatically classified. Manual review of the original script is required to determine business logic."
                }
            }
        } else {
            $scriptAnalysisSteps += '1. Embedded PowerShell script detected but body could not be extracted from XOML. Manual review of the workflow XOML is required to understand the script logic.'
        }
        # Resolve parent MPR context for trigger/scope
        $mprContextText = ''
        $lcwTemplate = 'Mover'
        $triggerText = 'Attribute-based or time-based.'
        $scopeText = ''
        if ($triggeredByRequestMpr) {
            $lcwTemplate = switch -Regex ($triggeredByRequestMpr.ActionType) { 'Create|Add' { 'Joiner' } 'Delete|Remove' { 'Leaver' } default { 'Mover' } }
            $mprContextText = "Triggered by MPR '$($triggeredByRequestMpr.DisplayName)' (Action: $($triggeredByRequestMpr.ActionType))."
            $triggerText = switch ($lcwTemplate) { 'Joiner' { 'employeeHireDate-based (fires before/on hire date).' } 'Leaver' { 'employeeLeaveDateTime-based (fires on/after last day).' } default { "Attribute change event (from MPR action type: $($triggeredByRequestMpr.ActionType))." } }
            $resSetCtx = Resolve-SetContext $triggeredByRequestMpr.ResourceCurrentSet
            if ($resSetCtx -and $resSetCtx.Filter) {
                $scopeText = "Execution scope: Users in Set '$($resSetCtx.Name)' (filter: $($resSetCtx.FilterReadable.Substring(0,[Math]::Min(120,$resSetCtx.FilterReadable.Length)))). Attributes: $($resSetCtx.Attributes)."
            }
        } else {
            # Check for Set Transition MPR
            $stMpr = $relatedMprs | Where-Object { $_.MPRType -ne 'Request' } | Select-Object -First 1
            if ($stMpr) {
                $stSetCtx = Resolve-SetContext $stMpr.ResourceCurrentSet
                if ($stSetCtx -and $stSetCtx.Filter) {
                    $mprContextText = "Triggered by Set Transition MPR '$($stMpr.DisplayName)'."
                    $triggerText = "Attribute change matching Set filter (attributes: $($stSetCtx.Attributes))."
                    $scopeText = "Execution scope: Set '$($stSetCtx.Name)' filter: $($stSetCtx.FilterReadable.Substring(0,[Math]::Min(120,$stSetCtx.FilterReadable.Length)))."
                }
            }
        }
        $fullRec = New-FullRec -Title "Lifecycle Workflow ($lcwTemplate) + Custom Task Extension (Logic App + Azure Automation)" -Description $wfDesc -Steps (@(
            $scriptAnalysisSteps
            "2. CONTEXT: $mprContextText",
            "3. CREATE LIFECYCLE WORKFLOW ($lcwTemplate template):",
            "   - Trigger: $triggerText",
            $(if($scopeText) { "   - $scopeText" } else { '   - Scope to target user population based on parent MPR resource set.' }),
            '4. Add a "Run a custom task extension" task in the LCW, backed by a Logic App:',
            '   - Logic App trigger: "When a HTTP request is received" (required for LCW custom tasks).',
            '   - Logic App actions: Azure Automation > Create Job (to run the migrated script as a Runbook).',
            '   - Logic App response: Return taskStatus (completed/failed) to LCW.',
            '5. Convert the MIM PowerShell script to an Azure Automation Runbook:',
            '   - Replace FIM/MIM cmdlets with Microsoft Graph SDK or Az.* module equivalents.',
            '   - Use Managed Identity for authentication (no stored credentials).',
            '   - Add error handling and logging to Log Analytics.',
            $(if($externalTarget){"6. $externalTarget"}else{'6. Test the full chain: LCW trigger > Logic App > Automation Runbook > verify outcome.'})
        )) -Details (@(
            $scriptAnalysisDetails
            $(if($mprContextText) { "Parent MPR: $mprContextText" } else { '' }),
            $(if($scopeText) { "Scope: $scopeText" } else { '' }),
            'Azure Automation benefits: native PowerShell execution, hybrid runbook worker for on-premises access, built-in credential management.',
            'Logic App serves as the HTTP-triggered bridge between LCW and Azure Automation (LCW cannot call Automation directly).',
            $(if($targetObjectContext){"EXTERNAL TARGET: Operations must target the external repository where '$targetObjectContext' data is stored, not Entra ID."}else{'For scripts that only call Graph API, you can skip Automation and implement logic directly in the Logic App with HTTP actions.'})
        )) -Template 'LCW'
    } elseif ($w.Activities -match 'UpdateResources') {
        # Data-driven: use actual referenced attributes
        $attrs = if ($w.ReferencedAttributes) { $w.ReferencedAttributes } else { 'unknown attributes' }
        if ($targetObjectContext) {
            # Updating non-User/Group objects
            if ($triggeredByRequestMpr) {
                $rec = 'Custom External UI + Lifecycle Workflow with custom task extension'
                $just = "Updates attributes on custom objects ('$targetObjectContext'). Requires external repository + custom UI for user-initiated changes."
                $conf = 'No Native Equivalent'
                $fullRec = New-FullRec -Title 'Custom UI + LCW Custom Task for External Object Updates' -Description $wfDesc -Steps @(
                    "1. This workflow updates attributes ($attrs) on custom object type '$targetObjectContext' triggered by user requests.",
                    '2. Since Entra ID does not support custom objects, the data lives in an external repository (Cosmos DB / Azure SQL).',
                    '3. For user-initiated updates (triggered from Request MPR), build a custom UI:',
                    '   - Power Apps connected to the external repository, or custom web app with Entra authentication.',
                    '   - The UI replaces the MIM Portal form that users previously used to make changes.',
                    '4. Behind the UI, use a Lifecycle Workflow with custom task extension (Logic App) to:',
                    '   - Validate the update request against business rules.',
                    '   - Execute the PATCH/PUT operation against the external repository API.',
                    '   - Log the change for audit trail in Azure Monitor.',
                    "5. The Logic App must target the external repository API (NOT Graph API) since '$targetObjectContext' is not an Entra object."
                ) -Details @(
                    "IMPORTANT: The Logic App operations target the external repository where '$targetObjectContext' data resides, not Microsoft Graph.",
                    'Power Apps + Dataverse provides the fastest path for building CRUD forms with built-in RBAC.',
                    'If approval is needed before updates, add an approval step in the Logic App using Power Automate Approvals connector.'
                ) -Template 'CustomUI'
            } else {
                $rec = 'Lifecycle Workflow with custom task extension (targets external repository)'
                $just = "Updates '$targetObjectContext' objects. Logic App must target external store, not Entra."
                $conf = 'Partial Equivalent'
                $fullRec = New-FullRec -Title 'LCW Custom Task Extension Targeting External Repository' -Description $wfDesc -Steps @(
                    "1. This workflow updates attributes ($attrs) on '$targetObjectContext' objects which don't exist in Entra ID.",
                    "2. Create a Lifecycle Workflow: $(if($triggeredByRequestMpr){ $trSetCtx = Resolve-SetContext $triggeredByRequestMpr.ResourceCurrentSet; if($trSetCtx -and $trSetCtx.FilterReadable){ "Scope from MPR '$($triggeredByRequestMpr.DisplayName)' Set '$($trSetCtx.Name)' filter: $($trSetCtx.FilterReadable.Substring(0,[Math]::Min(150,$trSetCtx.FilterReadable.Length)))." } else { "Triggered by MPR '$($triggeredByRequestMpr.DisplayName)' (Action: $($triggeredByRequestMpr.ActionType)). Use the MPR action type to select LCW template." } } else { 'No parent MPR found — this may be a Set Transition WF. Use attribute-based trigger.' })",
                    '3. Add a "Run a custom task extension" task backed by a Logic App:',
                    '   - HTTP trigger receives the event context from LCW.',
                    "   - HTTP action performs PATCH against the external repository API where '$targetObjectContext' data is stored.",
                    '   - Response returns taskStatus to LCW.',
                    "4. The Logic App targets the external repository (Cosmos DB / Azure SQL / custom API) — NOT Microsoft Graph, since '$targetObjectContext' is not an Entra object type.",
                    '5. Implement retry logic and error handling for external system availability.'
                ) -Details @(
                    "IMPORTANT: All CRUD operations must target the external data store, not Entra ID. '$targetObjectContext' objects cannot exist in the directory.",
                    'Use Managed Identity to authenticate the Logic App to Azure-hosted repositories.',
                    'For third-party APIs, store credentials in Azure Key Vault and reference from Logic App.'
                ) -Template 'LCW'
            }
        } else {
            $rec = 'Lifecycle Workflow with custom task extension'
            $just = "Updates attributes: $attrs. Use LCW task with Logic App calling Graph API PATCH."
            $conf = 'Direct Equivalent'
            $fullRec = New-FullRec -Title 'LCW Custom Task: Update User/Group Attributes' -Description $wfDesc -Steps @(
                "1. This workflow updates the following attributes on users/groups: $attrs.",
                "2. Create a Lifecycle Workflow: $(if($triggeredByRequestMpr){ $trSetCtx2 = Resolve-SetContext $triggeredByRequestMpr.ResourceCurrentSet; $lcwT = switch -Regex ($triggeredByRequestMpr.ActionType) { 'Create|Add' {'Joiner'} 'Delete|Remove' {'Leaver'} default {'Mover'} }; "Use $lcwT template (based on MPR '$($triggeredByRequestMpr.DisplayName)' action: $($triggeredByRequestMpr.ActionType)).$(if($trSetCtx2 -and $trSetCtx2.FilterReadable){" Scope from Set '$($trSetCtx2.Name)': $($trSetCtx2.FilterReadable.Substring(0,[Math]::Min(120,$trSetCtx2.FilterReadable.Length)))."}else{''})"}else{'No parent MPR found. Default to Mover template with attribute-based trigger.'})",
                '3. Add a "Run a custom task extension" task backed by a Logic App:',
                '   - HTTP trigger: Receives userId and context from LCW.',
                "   - HTTP action: PATCH https://graph.microsoft.com/v1.0/users/{userId} with body: { $($attrs -replace '\|', ', ') }.",
                '   - Response: Return taskStatus (completed/failed) to LCW.',
                '4. For group membership updates: prefer the built-in LCW tasks "Add user to group" / "Remove user from group".',
                '5. For manager assignment: use built-in LCW task "Assign manager" if available, otherwise Graph API PUT /users/{id}/manager/$ref.'
            ) -Details @(
                "Specific attributes to update: $attrs. Map each to the corresponding Graph API property name.",
                'Built-in LCW tasks that may cover some of these updates without needing a Logic App: Add to group, Remove from group, Enable account, Disable account.',
                'For bulk attribute updates, use Microsoft Graph batch endpoint ($batch) in the Logic App for efficiency.'
            ) -Template 'LCW'
        }
    } elseif ($w.Activities -match 'CreateResource') {
        if ($targetObjectContext) {
            $rec = 'Custom External UI + Lifecycle Workflow with custom task extension'
            $just = "Creates custom objects ('$targetObjectContext'). Requires external repo + custom UI."
            $conf = 'No Native Equivalent'
            $fullRec = New-FullRec -Title 'Custom UI for External Object Creation' -Description $wfDesc -Steps @(
                "1. This workflow creates objects of type '$targetObjectContext' which cannot exist in Entra ID.",
                '2. Build a custom UI (Power Apps or web app) for users to initiate creation requests.',
                '3. Behind the UI, a Lifecycle Workflow with custom task extension (Logic App) handles:',
                '   - POST to the external repository API to create the object.',
                '   - Populate required attributes from the request context.',
                '   - Return creation status and object ID to the caller.',
                "4. All operations target the external repository — '$targetObjectContext' cannot be created in Entra ID.",
                "5. $(if($triggeredByRequestMpr){ $pGuid = ($triggeredByRequestMpr.PrincipalSet -replace 'urn:uuid:','').Trim(); $pName = if($guidToName.ContainsKey($pGuid)){$guidToName[$pGuid]}else{'?'}; "Implement authorization: Only members of '$pName' (MPR principal set) should be allowed to create objects. Enforce in the Logic App or Power App RBAC." }else{'Implement authorization checks matching the original MPR permissions.'})"
            ) -Details @(
                "IMPORTANT: The Logic App creates objects in the external repository, not in Entra ID.",
                'If the MIM Portal form collected specific fields, replicate those in the Power Apps form.',
                'Add Power Automate Approvals if the original MPR had authorization workflows.'
            ) -Template 'CustomUI'
        } else {
            $rec = 'Lifecycle Workflow - Joiner template'
            $just = 'Resource creation maps to LCW joiner flow.'
            $conf = 'Direct Equivalent'
            $fullRec = New-FullRec -Title 'Configure Lifecycle Workflow - Joiner Template' -Description $wfDesc -Steps @(
                '1. Create a Lifecycle Workflow using the "Onboard new hire employee" (Joiner) template.',
                '2. Trigger settings:',
                '   - Trigger type: Attribute-based (employeeHireDate) or Time-based (days before/after hire date).',
                "   - Scope: $(if($triggeredByRequestMpr){ $jSetCtx = Resolve-SetContext $triggeredByRequestMpr.ResourceCurrentSet; if($jSetCtx -and $jSetCtx.FilterReadable){"From MPR '$($triggeredByRequestMpr.DisplayName)' Set '$($jSetCtx.Name)': $($jSetCtx.FilterReadable.Substring(0,[Math]::Min(150,$jSetCtx.FilterReadable.Length)))."}else{"Based on MPR '$($triggeredByRequestMpr.DisplayName)' targeting '$($triggeredByRequestMpr.ActionType)'."}  }else{'All new hires or define specific scope rules matching the original MIM trigger.'})",
                '3. Pre-hire tasks (run before start date):',
                '   - Generate Temporary Access Pass (TAP) and send to manager.',
                '   - Send welcome email with onboarding instructions.',
                '4. Day-of-hire tasks:',
                '   - Enable user account.',
                '   - Add user to required groups.',
                '   - Request access package assignment (for app provisioning).',
                '5. Post-hire tasks:',
                '   - Send reminder email (training, orientation).',
                '   - Custom task extension for any additional logic (Logic App).'
            ) -Details @(
                'Joiner template supports pre-hire (negative offset from hire date), day-of, and post-hire (positive offset) task scheduling.',
                'TAP generation provides passwordless first sign-in experience.',
                'If MIM created resources in external systems, add a custom task extension calling a Logic App that provisions to those systems.'
            ) -Template 'LCW'
        }
    } elseif ($w.Activities -match 'DeleteResources') {
        if ($targetObjectContext) {
            $rec = 'Custom External UI + Lifecycle Workflow with custom task extension'
            $just = "Deletes custom objects ('$targetObjectContext'). Requires external repo + custom UI."
            $conf = 'No Native Equivalent'
            $fullRec = New-FullRec -Title 'Custom UI for External Object Deletion' -Description $wfDesc -Steps @(
                "1. This workflow deletes objects of type '$targetObjectContext' which are stored externally.",
                '2. If triggered by user request (Request MPR), build a custom UI for deletion confirmation.',
                '3. Behind the UI, a Lifecycle Workflow with custom task extension (Logic App) handles:',
                '   - DELETE against the external repository API.',
                '   - Cascade cleanup of related records if needed.',
                '   - Audit logging of the deletion event.',
                "4. All operations target the external repository — '$targetObjectContext' does not exist in Entra ID.",
                '5. Implement soft-delete with retention period if the original MIM process supported undo.'
            ) -Details @(
                "IMPORTANT: Deletion operations target the external repository, not Entra ID.",
                'Consider soft-delete pattern: mark as deleted, then permanently remove after retention period.',
                'Log all deletions to Azure Monitor for compliance and audit requirements.'
            ) -Template 'CustomUI'
        } else {
            $rec = 'Lifecycle Workflow - Leaver template'
            $just = 'Deletion maps to LCW leaver (disable then delete).'
            $conf = 'Direct Equivalent'
            $fullRec = New-FullRec -Title 'Configure Lifecycle Workflow - Leaver Template' -Description $wfDesc -Steps @(
                '1. Create a Lifecycle Workflow using the "Offboard an employee" (Leaver) template.',
                '2. Trigger settings:',
                '   - Trigger type: Attribute-based (employeeLeaveDateTime) or Time-based (days before/after leave date).',
                "   - Scope: $(if($triggeredByRequestMpr){ $lSetCtx = Resolve-SetContext $triggeredByRequestMpr.ResourceCurrentSet; if($lSetCtx -and $lSetCtx.FilterReadable){"From MPR '$($triggeredByRequestMpr.DisplayName)' Set '$($lSetCtx.Name)': $($lSetCtx.FilterReadable.Substring(0,[Math]::Min(150,$lSetCtx.FilterReadable.Length)))."}else{"Based on MPR '$($triggeredByRequestMpr.DisplayName)' targeting '$($triggeredByRequestMpr.ActionType)'."}  }else{'All departing users or define scope matching the original MIM trigger.'})",
                '3. Pre-offboarding tasks (before last day):',
                '   - Send offboarding notification to manager.',
                '   - Revoke access package assignments.',
                '4. Last-day tasks:',
                '   - Disable user account.',
                '   - Remove user from all groups.',
                '   - Remove all access package assignments.',
                '   - Revoke sign-in sessions.',
                '5. Post-offboarding tasks (retention period):',
                '   - Delete user account (after configurable retention: 30/60/90 days).',
                '   - Custom task extension for external system deprovisioning (Logic App).',
                '6. Configure task failure handling: continue on error, notification on failure.'
            ) -Details @(
                'Best practice: Disable first, delete after retention period. This allows recovery if offboarding was in error.',
                'Leaver workflows integrate with Access Reviews for just-in-time access removal.',
                'For MIM delete cascades to external systems, add custom task extensions calling Logic Apps per target system.'
            ) -Template 'LCW'
        }
    } elseif ($w.Activities -match 'SendEmailNotification') {
        $rec = 'Lifecycle Workflow with built-in email task'
        $just = 'Notification. Use LCW built-in "Send email" task.'
        $conf = 'Direct Equivalent'
        $fullRec = New-FullRec -Title 'LCW Built-in Email Task' -Description $wfDesc -Steps @(
            '1. Add the built-in "Send email" task to the appropriate Lifecycle Workflow (Joiner/Mover/Leaver).',
            '2. Configure the email task with:',
            "   - Subject: $(if($w.EmbeddedScripts -and $w.EmbeddedScripts -match 'Subject[=:]?\s*[''"]([^''"]+)') { "From WF XOML: '$($Matches[1])'." } elseif($triggeredByRequestMpr) { "Related to MPR '$($triggeredByRequestMpr.DisplayName)' ($($triggeredByRequestMpr.ActionType)). Compose subject reflecting this action." } else { 'Extract from the WF XOML EmailSubject property.' })",
            '   - Body: Use dynamic content placeholders: {{userDisplayName}}, {{managerDisplayName}}, {{userEmail}}.',
            '   - CC recipients: Map from original notification recipients.',
            '3. If the email requires rich HTML formatting or attachments beyond LCW capabilities:',
            '   - Add a "Run a custom task extension" task instead.',
            '   - The Logic App uses Office 365 Outlook > Send an email (V2) connector with full HTML body support.',
            '4. For approval notifications: These are handled automatically by Access Package built-in notifications (no custom setup).'
        ) -Details @(
            'LCW email task supports basic templating with user/manager context variables.',
            'For complex templates (HTML, attachments, conditional content), use LCW custom task extension backed by Logic App with O365 connector.',
            'O365 connector supports: To, CC, BCC, attachments, importance flag, full HTML body.'
        ) -Template 'LCW'
    } elseif ($w.Activities -match 'RequestApproval') {
        $rec = 'Access Package with approval policy'
        $just = 'Approval maps to Access Package approval flows.'
        $conf = 'Direct Equivalent'
        $fullRec = New-FullRec -Title 'Configure Access Package Approval Policy' -Description $wfDesc -Steps @(
            '1. Create or update an Access Package Assignment Policy with approval settings:',
            '   - Approval required: Yes',
            '   - Number of stages: Match MIM approval levels (1-stage for simple, 2-stage for escalation).',
            '2. Stage 1 configuration:',
            "   - Approvers: $(if($triggeredByRequestMpr){ $pG2 = ($triggeredByRequestMpr.PrincipalSet -replace 'urn:uuid:','').Trim(); $pN2 = if($guidToName.ContainsKey($pG2)){$guidToName[$pG2]}else{'?'}; "Principal Set '$pN2' defines the requestor scope. For approvers, use manager-as-approver if the WF used ManagerApproval, or use the specific group/user from the AuthZ WF." }else{'Use manager-as-approver or specific group/user based on original WF configuration.'})",
            '   - Approval timeout: Match MIM timeout (default 14 days).',
            '   - Approver justification required: Yes.',
            '3. Stage 2 configuration (if MIM had escalation):',
            '   - Fallback approvers: Secondary approval group or alternate managers.',
            '   - Escalation: Enable with timeout from Stage 1.',
            '4. Requestor experience:',
            '   - Justification required: Yes (maps to MIM reason field).',
            '   - Questions: Add custom questions if MIM collected additional info.',
            '5. Post-approval: Configure auto-assignment or manual fulfillment.'
        ) -Details @(
            'Best practices: Set reasonable timeouts (7-14 days), enable email notifications for pending approvals.',
            'Manager-as-approver: Use "Requestor manager" as approver type for automatic manager resolution.',
            'For complex approval chains beyond 2 stages, use LCW custom task extension with Logic App calling Power Automate Approvals connector.',
            'Separation of duties: Different approvers per stage prevents self-approval.'
        ) -Template 'AP'
    } elseif ($w.Activities -match 'FunctionActivity') {
        $rec = 'Lifecycle Workflow with custom task extension'
        $just = 'MIMWAL function. Map to LCW custom task backed by Logic App.'
        $conf = 'Partial Equivalent'
        $externalNote = if ($targetObjectContext) { "IMPORTANT: This workflow targets '$targetObjectContext' objects stored in an external repository. The Logic App must perform operations against that external system (Cosmos DB, Azure SQL, or third-party API), NOT against Entra ID Graph API." } else { '' }
        $fullRec = New-FullRec -Title 'LCW Custom Task Extension (Logic App)' -Description $wfDesc -Steps @(
            '1. This MIMWAL Function Activity contains custom business logic that must be migrated to a Logic App.',
            '2. Create a Lifecycle Workflow to orchestrate the process:',
            "   - Template: $(if($triggeredByRequestMpr){ $fLcwT = switch -Regex ($triggeredByRequestMpr.ActionType) { 'Create|Add' {'Joiner'} 'Delete|Remove' {'Leaver'} default {'Mover'} }; "$fLcwT (based on MPR '$($triggeredByRequestMpr.DisplayName)' action: $($triggeredByRequestMpr.ActionType))." }else{'Select Joiner/Mover/Leaver based on the lifecycle event this WF handles.'})",
            '   - Add a "Run a custom task extension" task.',
            '3. Create a Logic App (Consumption or Standard tier):',
            '   - Trigger: "When a HTTP request is received" (required for LCW custom task extensions).',
            '   - Request body JSON schema: define based on the data the function needs (user ID, attributes, etc.).',
            '4. Implement business logic with Logic App actions:',
            '   - HTTP actions for API calls (Graph API for Entra objects, or external API for custom objects).',
            '   - Condition actions for branching logic (replacing MIMWAL If/Then).',
            '   - For each loops for batch operations.',
            '5. Add Response action: Return taskStatus (completed/failed) to LCW.',
            '6. Register the Logic App as a Custom Task Extension in Entra ID Governance.',
            $(if($externalNote){$externalNote}else{'7. Test end-to-end: LCW trigger > Logic App execution > verify outcome in target system.'})
        ) -Details @(
            'MIMWAL common functions and their Logic App equivalents:',
            '  - UpdateLookup: HTTP PATCH to Graph API (or external API for custom objects)',
            '  - CreateResource: HTTP POST to Graph API (or external API)',
            '  - DeleteResource: HTTP DELETE to Graph API (or external API)',
            '  - EmailNotification: O365 Outlook Send email connector',
            '  - RunPowerShell: Azure Automation Runbook (invoked via Logic App connector)',
            '  - GenerateUniqueValue: Expression functions or Azure Function',
            'Logic App managed identity: Use system-assigned MI with appropriate API permissions for secure access.',
            $(if($targetObjectContext){"EXTERNAL TARGET: All data operations must target the repository where '$targetObjectContext' is stored."}else{'Error handling: Configure run-after settings and try/catch patterns with Scope actions.'})
        ) -Template 'LCW'
    } elseif ($w.Activities -match 'GenerateUniqueValue') {
        $rec = 'Inbound Provisioning API SelectUniqueValue()'
        $just = 'Unique value generation in provisioning expressions.'
        $conf = 'Direct Equivalent'
        $fullRec = New-FullRec -Title 'Use Provisioning Expression Function' -Description $wfDesc -Steps @(
            '1. In Entra ID provisioning attribute mappings, use the SelectUniqueValue() expression function.',
            '2. Example: SelectUniqueValue(Join(".", [givenName], [surname], "@contoso.com"), Join(".", [givenName], Mid([surname],1,1), "@contoso.com"))',
            '3. The function tries each expression in order until a unique value is found in the directory.',
            '4. Configure in: Enterprise App > Provisioning > Attribute Mappings > target attribute > Expression.'
        ) -Details @(
            'SelectUniqueValue supports up to 10 expression parameters tried in order.',
            'Works with Inbound Provisioning API and app provisioning attribute mappings.',
            'For complex generation logic beyond expressions, use a LCW custom task extension (Logic App) as a pre-processing step.'
        ) -Template 'Provisioning'
    } else {
        $rec = 'Lifecycle Workflow with custom task extension'
        $just = 'Manual analysis needed. Default to LCW with Logic App custom task.'
        $conf = 'Review'
        $fullRec = New-FullRec -Title 'Manual Review - Default to LCW Custom Task' -Description $wfDesc -Steps @(
            '1. This workflow uses activities not automatically mapped to Entra ID equivalents.',
            "2. Activities detected: $($w.Activities)",
            '3. Default recommendation: Create a Lifecycle Workflow with a "Run a custom task extension" task.',
            '4. The custom task extension (Logic App) should implement the equivalent business logic.',
            "5. $(if($triggeredByRequestMpr){"This WF is triggered by MPR '$($triggeredByRequestMpr.DisplayName)' (Action: $($triggeredByRequestMpr.ActionType)). Use this context to determine the LCW template and scope."}else{"No parent MPR found — this WF may be orphaned or referenced by a built-in MPR. Validate if it is still needed before migrating."})"
        ) -Details @('For unrecognized patterns, a combination of Lifecycle Workflow + Logic App custom task extension typically covers the requirement.', 'Analyze the workflow XOML to understand the exact business requirement before implementing.') -Template 'Review'
    }
    # === Per-activity secondary recommendations (Change 3) ===
    # If workflow has multiple activities, append guidance for each non-primary activity
    $activityList = ($w.Activities -split ',') | ForEach-Object { $_.Trim() } | Where-Object { $_ }
    if ($activityList.Count -gt 1 -and $fullRec) {
        # Determine which activity was the "primary" (the one that matched the if/elseif)
        $primaryActivity = ''
        if ($w.HasSyncRuleScope -eq 'Yes') { $primaryActivity = 'AddToSyncRuleScope' }
        elseif ('RunPowerShellScript' -in $activityList) { $primaryActivity = 'RunPowerShellScript' }
        elseif ('UpdateResources' -in $activityList) { $primaryActivity = 'UpdateResources' }
        elseif ('CreateResource' -in $activityList) { $primaryActivity = 'CreateResource' }
        elseif ('DeleteResources' -in $activityList) { $primaryActivity = 'DeleteResources' }
        elseif ('SendEmailNotification' -in $activityList) { $primaryActivity = 'SendEmailNotification' }
        elseif ('RequestApproval' -in $activityList) { $primaryActivity = 'RequestApproval' }
        elseif ('FunctionActivity' -in $activityList) { $primaryActivity = 'FunctionActivity' }
        elseif ('GenerateUniqueValue' -in $activityList) { $primaryActivity = 'GenerateUniqueValue' }
        $secondaryActivities = $activityList | Where-Object { $_ -ne $primaryActivity }
        if ($secondaryActivities.Count -gt 0) {
            $additionalSteps = @("Additional activities in this workflow that also need migration:")
            foreach ($secAct in $secondaryActivities) {
                $secRec = Get-ActivityRecommendation -Activity $secAct -TargetObjectContext $targetObjectContext -ReferencedAttributes $w.ReferencedAttributes
                $additionalSteps += "  - $secAct -> $secRec"
            }
            $fullRec.Steps = @($fullRec.Steps) + $additionalSteps
        }
    }
    $w | Add-Member -NotePropertyName Recommendation -NotePropertyValue $rec -Force
    $w | Add-Member -NotePropertyName Justification -NotePropertyValue $just -Force
    $w | Add-Member -NotePropertyName Confidence -NotePropertyValue $conf -Force
    $w | Add-Member -NotePropertyName FullRec -NotePropertyValue $fullRec -Force
}

# Set recs — CONTEXT-AWARE: recommendation depends on HOW the Set is used across MPRs/WFs
foreach ($s in $customSets) {
    # Extract clean XPath from the raw filter XML
    $cleanFilter = ''
    if ($s.Filter) {
        $decodedF = [System.Web.HttpUtility]::HtmlDecode($s.Filter)
        if ($decodedF -match '(?s)<Filter[^>]*>(.+?)</Filter>') { $cleanFilter = $Matches[1].Trim() }
        elseif ($decodedF -match '^\s*/') { $cleanFilter = $decodedF.Trim() }
        else { $cleanFilter = $decodedF.Substring(0, [Math]::Min(200, $decodedF.Length)) }
    }
    $setDesc = "Set '$($s.DisplayName)' (Membership: $($s.MembershipType))."
    if ($cleanFilter) { $setDesc += " XPath Filter: $($cleanFilter.Substring(0,[Math]::Min(300,$cleanFilter.Length)))" }
    if ($s.Description) { $setDesc += " Description: $($s.Description)." }
    if ($s.ReferencedAttributes) { $setDesc += " Uses attributes: $($s.ReferencedAttributes)." }

    # --- CROSS-COMPONENT ANALYSIS: find ALL MPRs using this Set and classify them ---
    $sGuid = $s.ObjectGuid
    $mprsAsPrincipal = @(); $mprsAsResource = @(); $mprsAsTransition = @()
    if ($sGuid) {
        $mprsAsPrincipal = @($customMprs | Where-Object { $_.PrincipalSet -match $sGuid -and $_.Disabled -ne 'True' })
        $mprsAsResource = @($customMprs | Where-Object { $_.ResourceCurrentSet -match $sGuid -and $_.MPRType -eq 'Request' -and $_.Disabled -ne 'True' })
        $mprsAsTransition = @($customMprs | Where-Object { ($_.ResourceCurrentSet -match $sGuid -or $_.ResourceFinalSet -match $sGuid) -and $_.MPRType -ne 'Request' -and $_.Disabled -ne 'True' })
    }

    # Classify MPR usage patterns
    $grantMprs = @($mprsAsResource | Where-Object { $_.GrantRight -match 'True' -and -not $_.ActionWorkflows -and -not $_.AuthorizationWorkflows })
    $actionWfMprs = @($mprsAsResource | Where-Object { $_.ActionWorkflows }) + @($mprsAsTransition | Where-Object { $_.ActionWorkflows })
    $authzMprs = @($mprsAsResource | Where-Object { $_.AuthorizationWorkflows })
    $principalOnlyMprs = @($mprsAsPrincipal | Where-Object { $sGuid -and $_.PrincipalSet -match $sGuid -and -not ($_.ResourceCurrentSet -match $sGuid) })

    # Determine target object type from filter
    $targetObjType = 'Person'
    if ($cleanFilter -match '^/(\w+)') { $targetObjType = $Matches[1] }

    # Collect all related WF activities and SR targets
    $relatedWfInfo = @(); $relatedSrTargets = @(); $relatedAuthzNames = @()
    foreach ($mpr in $actionWfMprs) {
        if ($mpr.ActionWorkflows) {
            foreach ($wg in ($mpr.ActionWorkflows -split '\|' | ForEach-Object { $_.Trim() -replace 'urn:uuid:','' } | Where-Object { $_ })) {
                $wfObj = $customWfs | Where-Object { $_.ObjectGuid -eq $wg } | Select-Object -First 1
                if ($wfObj) {
                    $relatedWfInfo += @{ Name = $wfObj.DisplayName; Activities = $wfObj.Activities; MprName = $mpr.DisplayName }
                    $srCtx = Resolve-SyncRuleContext $wfObj
                    if ($srCtx) { $relatedSrTargets += $srCtx }
                }
            }
        }
    }
    foreach ($mpr in $authzMprs) {
        if ($mpr.AuthorizationWorkflows) {
            foreach ($wg in ($mpr.AuthorizationWorkflows -split '\|' | ForEach-Object { $_.Trim() -replace 'urn:uuid:','' } | Where-Object { $_ })) {
                if ($guidToName.ContainsKey($wg)) { $relatedAuthzNames += $guidToName[$wg] }
            }
        }
    }
    $wfActivitiesText = ($relatedWfInfo | ForEach-Object { $_.Activities } | Where-Object { $_ } | Select-Object -Unique) -join ', '
    $srTargetsText = if ($relatedSrTargets.Count -gt 0) { ($relatedSrTargets | ForEach-Object { "'$($_.Name)' -> $($_.ConnectedSystem) ($($_.ConnectedObjectType))" }) -join '; ' } else { '' }

    # Collect attributes granted by permission MPRs
    $grantedAttrs = ($grantMprs | ForEach-Object { $_.ActionParameters } | Where-Object { $_ }) -join ', '
    $customGrantedAttrs = @(); $builtinGrantedAttrs = @()
    if ($grantedAttrs) {
        foreach ($attr in ($grantedAttrs -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })) {
            $isCustom = $schemaRows | Where-Object { $_.AttributeName -eq $attr -and $_.DeltaConfidence -match 'Custom' } | Select-Object -First 1
            if ($isCustom) { $customGrantedAttrs += $attr } else { $builtinGrantedAttrs += $attr }
        }
    }

    # Helper: translate XPath to dynamic rule
    $dynRule = ''
    if ($cleanFilter -match '/Person\[(.+)\]') {
        $predicate = $Matches[1]
        $dynRule = $predicate -replace '=\s*"([^"]*)"',' -eq "$1"' -replace '!=\s*"([^"]*)"',' -ne "$1"' -replace 'starts-with\((\w+),\s*"([^"]*)"\)','($1 -startsWith "$2")' -replace 'contains\((\w+),\s*"([^"]*)"\)','($1 -contains "$2")'
        $dynRule = $dynRule -replace '\band\b',' -and ' -replace '\bor\b',' -or '
        $dynRule = "(user.$dynRule)"
    }

    # Helper: resolve principal set names from grant MPRs
    $grantRequestorNames = ($grantMprs | ForEach-Object { $prG = ($_.PrincipalSet -replace 'urn:uuid:','').Trim(); if ($prG -and $guidToName.ContainsKey($prG)) { $guidToName[$prG] } else { '(unknown)' } } | Select-Object -Unique) -join ', '

    # --- Build MPR usage summary ---
    $mprUsageLines = @()
    if ($grantMprs.Count -gt 0) { $mprUsageLines += "PERMISSION GRANTS ($($grantMprs.Count)): $(($grantMprs | ForEach-Object { "'$($_.DisplayName)' grants $($_.ActionType) on [$($_.ActionParameters)]" }) -join '; ')" }
    if ($actionWfMprs.Count -gt 0) { $mprUsageLines += "ACTION WORKFLOWS ($($actionWfMprs.Count)): $(($relatedWfInfo | ForEach-Object { "'$($_.Name)' ($($_.Activities)) via MPR '$($_.MprName)'" }) -join '; ')" }
    if ($authzMprs.Count -gt 0) { $mprUsageLines += "APPROVAL ($($authzMprs.Count)): $(($authzMprs | ForEach-Object { "'$($_.DisplayName)'" }) -join ', ') requires approval via $($relatedAuthzNames -join ', ')" }
    if ($principalOnlyMprs.Count -gt 0) { $mprUsageLines += "AS REQUESTOR SCOPE ($($principalOnlyMprs.Count)): $(($principalOnlyMprs | ForEach-Object { $rn = ($_.ResourceCurrentSet -replace 'urn:uuid:','').Trim(); $rnN = if($guidToName.ContainsKey($rn)){$guidToName[$rn]}else{$rn}; "'$($_.DisplayName)' targets '$rnN'" }) -join '; ')" }
    $mprUsageSummary = if ($mprUsageLines.Count -gt 0) { $mprUsageLines -join '. ' } else { 'Not referenced by any custom MPR.' }

    # --- ROUTE RECOMMENDATION based on dominant MPR usage ---
    if ($targetObjType -notin @('Person','Group','user','Computer') -and $targetObjType -match '^Msc|^Custom|^[A-Z][a-z]') {
        # Non-standard object type -> Custom UI
        $s | Add-Member -NotePropertyName Recommendation -NotePropertyValue 'Custom UI (Power Platform)' -Force
        $s | Add-Member -NotePropertyName Justification -NotePropertyValue "Targets custom object type '$targetObjType'. No Entra equivalent. $mprUsageSummary" -Force
        $s | Add-Member -NotePropertyName Confidence -NotePropertyValue 'No Native Equivalent' -Force
        $s | Add-Member -NotePropertyName FullRec -NotePropertyValue (New-FullRec -Title "Custom Power Platform UI for '$targetObjType' Objects" -Description $setDesc -Steps @(
            "1. CURRENT STATE: Set '$($s.DisplayName)' filters objects of type '$targetObjType' (XPath: $cleanFilter)."
            "2. CROSS-COMPONENT ANALYSIS: $mprUsageSummary"
            "3. Since '$targetObjType' has no Entra equivalent, build a Power Apps canvas app connected to Dataverse or Azure SQL."
            "4. $(if($grantMprs.Count -gt 0){"$($grantMprs.Count) MPR(s) grant attribute access [$grantedAttrs] to requestors [$grantRequestorNames]. Implement equivalent RBAC roles in the Power App."}else{'No permission grants reference this Set.'})"
            "5. $(if($actionWfMprs.Count -gt 0){"$($actionWfMprs.Count) MPR(s) trigger workflows ($wfActivitiesText). Implement as Power Automate flows behind the app.$(if($srTargetsText){" SR targets: $srTargetsText."}else{''})"}else{'No action workflows reference this Set.'})"
            "6. $(if($relatedAuthzNames.Count -gt 0){"Approval is required via '$($relatedAuthzNames -join ', ')'. Add Power Automate Approvals in the app."}else{'No approval workflows reference this Set.'})"
        ) -Details @(
            "Object type: $targetObjType. Filter: $cleanFilter"
            "MPR usage: $mprUsageSummary"
        ) -Template 'CustomUI') -Force

    } elseif ($actionWfMprs.Count -gt 0) {
        # Set used in MPRs that trigger Action Workflows -> LCW scope
        $s | Add-Member -NotePropertyName Recommendation -NotePropertyValue 'Lifecycle Workflow Scope (Execution Condition)' -Force
        $s | Add-Member -NotePropertyName Justification -NotePropertyValue "Used in $($actionWfMprs.Count) MPR(s) with action WFs ($wfActivitiesText). Becomes LCW execution condition." -Force
        $s | Add-Member -NotePropertyName Confidence -NotePropertyValue 'Partial Equivalent' -Force
        $s | Add-Member -NotePropertyName FullRec -NotePropertyValue (New-FullRec -Title 'Use as Lifecycle Workflow Execution Condition' -Description $setDesc -Steps @(
            "1. CURRENT STATE: Set '$($s.DisplayName)' (filter: $cleanFilter) scopes $($actionWfMprs.Count) MPR(s) that trigger action workflows."
            "2. CROSS-COMPONENT ANALYSIS: $($mprUsageLines -join "`n   ")"
            "3. WORKFLOW ACTIVITIES triggered from this scope: $wfActivitiesText.$(if($srTargetsText) { " Provisioning targets: $srTargetsText." } else { '' })"
            "4. LCW EXECUTION CONDITION: $(if($dynRule){"Translate the Set filter to: $dynRule"}else{"Translate XPath '$cleanFilter' to Entra dynamic rule syntax."})"
            "5. Create Lifecycle Workflow(s) scoped by this execution condition. Map each WF activity: UpdateResources->Graph PATCH, SendEmail->Email task, AddToSyncRuleScope->Access Package assignment."
            $(if($relatedAuthzNames.Count -gt 0){"6. $($relatedAuthzNames.Count) approval workflow(s) also reference this scope ($($relatedAuthzNames -join ', ')). Add an approval step in the Access Package policy."}else{"6. No approval workflows reference this scope — no AP approval needed."})
        ) -Details @(
            "Original XPath: $cleanFilter. Attributes: $(if($s.ReferencedAttributes){$s.ReferencedAttributes}else{'none detected'})."
            "Related workflows: $(($relatedWfInfo | ForEach-Object { "'$($_.Name)' ($($_.Activities))" }) -join ', ')"
            $(if($srTargetsText) { "Sync Rule targets: $srTargetsText" } else { '' })
        ) -Template 'LCW') -Force

    } elseif ($grantMprs.Count -gt 0 -and $targetObjType -in @('Person','user')) {
        # Set used in MPRs that grant permissions on Person/User
        if ($customGrantedAttrs.Count -gt 0) {
            # Custom attributes -> Custom Security Attributes with scoped RBAC
            $s | Add-Member -NotePropertyName Recommendation -NotePropertyValue 'Custom Security Attributes (scoped RBAC)' -Force
            $s | Add-Member -NotePropertyName Justification -NotePropertyValue "Grants permission on custom attrs [$($customGrantedAttrs -join ', ')] to [$grantRequestorNames]. Use CSA + Attribute Assignment Administrator." -Force
            $s | Add-Member -NotePropertyName Confidence -NotePropertyValue 'Partial Equivalent' -Force
            $s | Add-Member -NotePropertyName FullRec -NotePropertyValue (New-FullRec -Title 'Custom Security Attributes with Scoped RBAC' -Description $setDesc -Steps @(
                "1. CURRENT STATE: Set '$($s.DisplayName)' (filter: $cleanFilter) scopes $($grantMprs.Count) MPR(s) granting permissions on CUSTOM attributes: [$($customGrantedAttrs -join ', ')]."
                "2. CROSS-COMPONENT ANALYSIS: $(($grantMprs | ForEach-Object { $prG = ($_.PrincipalSet -replace 'urn:uuid:','').Trim(); $pN = if($guidToName.ContainsKey($prG)){$guidToName[$prG]}else{'?'}; "'$($_.DisplayName)' allows $($_.ActionType) on [$($_.ActionParameters)] by '$pN'" }) -join '; ')"
                "3. CREATE CUSTOM SECURITY ATTRIBUTE SET in Entra ID for: $($customGrantedAttrs -join ', ')."
                "4. ASSIGN RBAC: Grant 'Attribute Assignment Administrator' role to requestor group(s) [$grantRequestorNames], scoped to the custom attribute set."
                "5. $(if($builtinGrantedAttrs.Count -gt 0){"BUILT-IN ATTRIBUTES also granted: [$($builtinGrantedAttrs -join ', ')]. For these, create an Administrative Unit $(if($s.MembershipType -eq 'Criteria-based' -and $dynRule){"with dynamic rule: $dynRule"}else{"matching this Set's membership"}) and assign scoped User Administrator role."}else{'All granted attributes are custom — CSA covers all permissions.'})"
            ) -Details @(
                "Custom attributes: $($customGrantedAttrs -join ', '). Built-in: $(if($builtinGrantedAttrs.Count -gt 0){$builtinGrantedAttrs -join ', '}else{'none'})."
                "Permission MPRs: $(($grantMprs | ForEach-Object { $_.DisplayName }) -join ', '). Requestors: $grantRequestorNames."
            ) -Template 'CSA') -Force
        } else {
            # Only built-in attributes -> Administrative Units
            $s | Add-Member -NotePropertyName Recommendation -NotePropertyValue 'Administrative Unit (scoped roles)' -Force
            $s | Add-Member -NotePropertyName Justification -NotePropertyValue "Grants permission on built-in attrs [$grantedAttrs] to [$grantRequestorNames]. Use AU with scoped User Administrator." -Force
            $s | Add-Member -NotePropertyName Confidence -NotePropertyValue 'Partial Equivalent' -Force
            $s | Add-Member -NotePropertyName FullRec -NotePropertyValue (New-FullRec -Title 'Administrative Unit with Scoped Directory Roles' -Description $setDesc -Steps @(
                "1. CURRENT STATE: Set '$($s.DisplayName)' (filter: $cleanFilter) scopes $($grantMprs.Count) MPR(s) granting built-in attributes: [$grantedAttrs]."
                "2. CROSS-COMPONENT ANALYSIS: $(($grantMprs | ForEach-Object { $prG = ($_.PrincipalSet -replace 'urn:uuid:','').Trim(); $pN = if($guidToName.ContainsKey($prG)){$guidToName[$prG]}else{'?'}; "'$($_.DisplayName)' allows $($_.ActionType) on [$($_.ActionParameters)] by '$pN'" }) -join '; ')"
                "3. CREATE ADMINISTRATIVE UNIT: $(if($s.MembershipType -eq 'Criteria-based' -and $dynRule){"Dynamic AU with rule: $dynRule."}elseif($s.MembershipType -eq 'Criteria-based'){"Dynamic AU — translate filter '$cleanFilter' to membership rule."}else{"Static AU — assign members matching the original Set."})"
                "4. ASSIGN SCOPED ROLES: Grant 'User Administrator' to requestor group(s) [$grantRequestorNames], scoped to this AU."
            ) -Details @(
                "Granted attributes: $grantedAttrs. Requestors: $grantRequestorNames."
                "Permission MPRs: $(($grantMprs | ForEach-Object { $_.DisplayName }) -join ', ')."
            ) -Template 'AU') -Force
        }

    } elseif ($grantMprs.Count -gt 0 -and $targetObjType -notin @('Person','user')) {
        # Grants on non-User objects (Group, etc.) -> Custom UI via Power Platform
        $s | Add-Member -NotePropertyName Recommendation -NotePropertyValue "Custom UI (Power Platform) for $targetObjType" -Force
        $s | Add-Member -NotePropertyName Justification -NotePropertyValue "Grants permission on '$targetObjType' attrs [$grantedAttrs] to [$grantRequestorNames]. Entra scoped roles don't cover this." -Force
        $s | Add-Member -NotePropertyName Confidence -NotePropertyValue 'No Native Equivalent' -Force
        $s | Add-Member -NotePropertyName FullRec -NotePropertyValue (New-FullRec -Title "Custom Power Platform UI for $targetObjType Permissions" -Description $setDesc -Steps @(
            "1. CURRENT STATE: Set '$($s.DisplayName)' (filter: $cleanFilter) scopes $($grantMprs.Count) MPR(s) granting permissions on '$targetObjType' objects for: [$grantedAttrs]."
            "2. CROSS-COMPONENT ANALYSIS: $(($grantMprs | ForEach-Object { "'$($_.DisplayName)' allows $($_.ActionType) on [$($_.ActionParameters)]" }) -join '; ')"
            "3. Entra scoped roles do not cover granular attribute permissions on '$targetObjType'. Build a Power Apps canvas app with Graph API."
            "4. Implement RBAC matching original requestor scope: $grantRequestorNames."
            "5. $(if($relatedAuthzNames.Count -gt 0){"Add Power Automate Approvals for the $($authzMprs.Count) MPR(s) requiring authorization via: $($relatedAuthzNames -join ', ')."}else{'No approval workflows are needed.'})"
        ) -Details @(
            "Object type: $targetObjType. Attributes: $grantedAttrs. Requestors: $grantRequestorNames."
            "Permission MPRs: $(($grantMprs | ForEach-Object { $_.DisplayName }) -join ', ')."
        ) -Template 'CustomUI') -Force

    } elseif ($authzMprs.Count -gt 0) {
        # Set used in MPRs with approval workflows
        $s | Add-Member -NotePropertyName Recommendation -NotePropertyValue 'Access Package (requestor/resource scope)' -Force
        $s | Add-Member -NotePropertyName Justification -NotePropertyValue "Used in $($authzMprs.Count) MPR(s) with approval WFs ($($relatedAuthzNames -join ', ')). Becomes AP scope." -Force
        $s | Add-Member -NotePropertyName Confidence -NotePropertyValue 'Direct Equivalent' -Force
        $s | Add-Member -NotePropertyName FullRec -NotePropertyValue (New-FullRec -Title 'Access Package Scope (Approval-Governed)' -Description $setDesc -Steps @(
            "1. CURRENT STATE: Set '$($s.DisplayName)' (filter: $cleanFilter) is used in $($authzMprs.Count) MPR(s) requiring approval: $(($authzMprs | ForEach-Object { "'$($_.DisplayName)'" }) -join ', ')."
            "2. APPROVAL WORKFLOWS: $($relatedAuthzNames -join ', '). These define the approval logic to replicate."
            "3. CREATE ACCESS PACKAGE: $(if($s.MembershipType -eq 'Criteria-based' -and $dynRule){"Create a Dynamic Group with rule: $dynRule. Use as requestor scope or resource scope in the AP."}elseif($s.MembershipType -eq 'Criteria-based'){"Create a Dynamic Group matching filter '$cleanFilter' for AP scope."}else{"Create a static group with same members for AP scope."})"
            "4. APPROVAL POLICY: Replicate approval from '$($relatedAuthzNames -join ', ')' as AP approval stages (manager, resource owner, or specific group)."
            '5. Enable access reviews for periodic validation. Set expiration for time-bound access.'
        ) -Details @(
            "Authorization MPRs: $(($authzMprs | ForEach-Object { $_.DisplayName }) -join ', '). Approval WFs: $($relatedAuthzNames -join ', ')."
            "Filter: $(if($cleanFilter){$cleanFilter}else{'(manual membership)'})"
        ) -Template 'AP') -Force

    } elseif ($mprsAsTransition.Count -gt 0) {
        # Set Transition MPRs with no action WFs -> Dynamic Group
        $s | Add-Member -NotePropertyName Recommendation -NotePropertyValue 'Dynamic Security Group' -Force
        $s | Add-Member -NotePropertyName Justification -NotePropertyValue "Used in $($mprsAsTransition.Count) Set Transition MPR(s) with no action WFs. Replace with Dynamic Group." -Force
        $s | Add-Member -NotePropertyName Confidence -NotePropertyValue 'Direct Equivalent' -Force
        $s | Add-Member -NotePropertyName FullRec -NotePropertyValue (New-FullRec -Title 'Dynamic Security Group (replaces Set Transition scope)' -Description $setDesc -Steps @(
            "1. CURRENT STATE: Set '$($s.DisplayName)' (filter: $cleanFilter) is used in $($mprsAsTransition.Count) Set Transition MPR(s): $(($mprsAsTransition | ForEach-Object { "'$($_.DisplayName)'" }) -join ', '). No action workflows — pure scope gate."
            "2. DYNAMIC GROUP RULE: $(if($dynRule){"$dynRule"}else{"Translate XPath '$cleanFilter' to Entra dynamic membership rule."})"
            '3. Create a Dynamic Security Group in Entra ID with the rule above.'
            '4. Assign downstream access or roles to this Dynamic Group (replaces the implicit scope).'
            '5. Validate membership count matches the MIM Set population before cutover.'
        ) -Details @(
            "Original XPath: $cleanFilter. Transition MPRs: $(($mprsAsTransition | ForEach-Object { $_.DisplayName }) -join ', ')."
        ) -Template 'DynGroup') -Force

    } elseif ($principalOnlyMprs.Count -gt 0) {
        # Set only used as Principal (requestor) scope -> Security Group for role assignment
        $s | Add-Member -NotePropertyName Recommendation -NotePropertyValue 'Security Group (requestor scope)' -Force
        $s | Add-Member -NotePropertyName Justification -NotePropertyValue "Used as requestor scope in $($principalOnlyMprs.Count) MPR(s). Convert to Security Group for Entra role assignment." -Force
        $s | Add-Member -NotePropertyName Confidence -NotePropertyValue 'Direct Equivalent' -Force
        $targetMprsSummary = ($principalOnlyMprs | ForEach-Object { $rn = ($_.ResourceCurrentSet -replace 'urn:uuid:','').Trim(); $rnN = if($guidToName.ContainsKey($rn)){$guidToName[$rn]}else{'?'}; "'$($_.DisplayName)' (targets '$rnN')" }) -join '; '
        $s | Add-Member -NotePropertyName FullRec -NotePropertyValue (New-FullRec -Title 'Security Group for Requestor Scope' -Description $setDesc -Steps @(
            "1. CURRENT STATE: Set '$($s.DisplayName)' (filter: $(if($cleanFilter){$cleanFilter}else{'manual membership'})) defines WHO can perform operations. Principal Set in $($principalOnlyMprs.Count) MPR(s): $targetMprsSummary"
            "2. $(if($s.MembershipType -eq 'Criteria-based' -and $dynRule){"Create a Dynamic Security Group with rule: $dynRule."}elseif($s.MembershipType -eq 'Criteria-based'){"Create a Dynamic Security Group matching filter '$cleanFilter'."}else{"Create a static Security Group and assign the same members."})"
            '3. Use this group for Entra role assignments (scoped to AUs if needed), Access Package requestor policies, or Conditional Access targeting.'
        ) -Details @(
            "Filter: $(if($cleanFilter){$cleanFilter}else{'(manual membership)'}). Principal in MPRs: $(($principalOnlyMprs | ForEach-Object { $_.DisplayName }) -join ', ')."
        ) -Template 'Group') -Force

    } else {
        # Fallback — Set not referenced by any MPR
        $s | Add-Member -NotePropertyName Recommendation -NotePropertyValue $(if($s.MembershipType -eq 'Criteria-based'){'Dynamic Security Group (standalone)'}else{'Static Security Group (standalone)'}) -Force
        $s | Add-Member -NotePropertyName Justification -NotePropertyValue "Not referenced by any active MPR. $(if($s.MembershipType -eq 'Criteria-based' -and $dynRule){"Dynamic rule: $dynRule."}elseif($cleanFilter){"Filter: $($cleanFilter.Substring(0,[Math]::Min(80,$cleanFilter.Length)))."}else{'Manual membership — evaluate for retirement.'})" -Force
        $s | Add-Member -NotePropertyName Confidence -NotePropertyValue 'Review' -Force
        $s | Add-Member -NotePropertyName FullRec -NotePropertyValue (New-FullRec -Title "$(if($s.MembershipType -eq 'Criteria-based'){'Dynamic'}else{'Static'}) Security Group (standalone)" -Description $setDesc -Steps @(
            "1. CURRENT STATE: Set '$($s.DisplayName)' (filter: $(if($cleanFilter){$cleanFilter}else{'none — manual membership'})). NOT referenced by any active MPR — may be obsolete or used for organizational grouping only."
            "2. $(if($s.MembershipType -eq 'Criteria-based' -and $dynRule){"DYNAMIC GROUP RULE: $dynRule"}elseif($s.MembershipType -eq 'Criteria-based'){"Translate XPath '$cleanFilter' to a dynamic group rule."}else{'Create a static Security Group if still needed, or retire this Set.'})"
            '3. Validate whether this Set is still needed. If not referenced by MPRs, it may be obsolete.'
        ) -Details @(
            "Original filter: $(if($cleanFilter){$cleanFilter}else{'(no filter — manual membership)'}). Membership type: $($s.MembershipType)."
        ) -Template 'Review') -Force
    }
}

# Sync Rule recs
foreach ($sr in $syncRules) {
    $maName = if ($guidToName.ContainsKey($sr.ConnectedSystem)) { $guidToName[$sr.ConnectedSystem] } else { $sr.ConnectedSystem }
    $sr | Add-Member -NotePropertyName ConnectedSystemName -NotePropertyValue $maName -Force
    $srDesc = "Synchronization Rule '$($sr.DisplayName)' — $(if($sr.Direction -match 'Inbound|0'){'Inbound'}else{'Outbound'}) sync between '$maName' ($($sr.ConnectedObjectType)) and MIM Metaverse ($($sr.MetaverseObjectType)). Precedence: $($sr.Precedence)."
    if ($sr.Direction -match 'Inbound|0') {
        if ($maName -match 'AD|Active Directory') {
            $sr | Add-Member -NotePropertyName Recommendation -NotePropertyValue 'Entra Connect Sync / Cloud Sync' -Force
            $sr | Add-Member -NotePropertyName Justification -NotePropertyValue 'Inbound from AD. Native cloud sync.' -Force
            $sr | Add-Member -NotePropertyName Confidence -NotePropertyValue 'Direct Equivalent' -Force
            $sr | Add-Member -NotePropertyName FullRec -NotePropertyValue (New-FullRec -Title 'Configure Entra Connect Cloud Sync' -Description $srDesc -Steps @(
                '1. Deploy Entra Connect Cloud Sync agent on-premises (lightweight, auto-updating).',
                '2. Configure inbound sync rules to match the MIM attribute flows.',
                '3. Map source AD attributes to target Entra ID attributes in provisioning configuration.',
                '4. Use expression builder for any transformation logic from the MIM sync rule.',
                '5. Configure scoping filters to match the MIM SR connector filter.'
            ) -Details @(
                'Cloud Sync is preferred over Connect Sync for new deployments (HA, auto-update, lightweight).',
                'For complex transformations not supported in expressions, use provisioning API with pre-processing Logic App.',
                'Attribute flow precedence: Map MIM SR precedence to sync rule priority in Cloud Sync.'
            ) -Template 'CloudSync') -Force
        } else {
            $sr | Add-Member -NotePropertyName Recommendation -NotePropertyValue 'Entra Inbound Provisioning API' -Force
            $sr | Add-Member -NotePropertyName Justification -NotePropertyValue "Inbound from $maName. API-driven provisioning." -Force
            $sr | Add-Member -NotePropertyName Confidence -NotePropertyValue 'Partial Equivalent' -Force
            $sr | Add-Member -NotePropertyName FullRec -NotePropertyValue (New-FullRec -Title 'Configure Inbound Provisioning API' -Description $srDesc -Steps @(
                "1. The MIM Sync Rule ingests data from '$maName'. Replace with API-driven inbound provisioning.",
                '2. Create an Inbound Provisioning API configuration in Entra ID.',
                '3. Build a Lifecycle Workflow with custom task extension (Logic App) to read from the source system and POST SCIM bulk requests.',
                '4. Map attribute flows from the MIM SR to SCIM attribute mappings.',
                '5. Configure matching rules (join criteria) equivalent to the MIM SR join/project rules.',
                '6. Schedule the Logic App to run on the same cadence as the MIM MA run profile.'
            ) -Details @(
                'Inbound Provisioning API accepts SCIM bulk request format for user provisioning.',
                'Logic App pattern: Recurrence trigger > Get data from source > For each > HTTP POST to provisioning API.',
                'Supports create, update, disable operations. Attribute mappings handle transformations.'
            ) -Template 'ProvAPI') -Force
        }
    } else {
        $sr | Add-Member -NotePropertyName Recommendation -NotePropertyValue 'Outbound Provisioning (SCIM) or LCW with custom task extension' -Force
        $sr | Add-Member -NotePropertyName Justification -NotePropertyValue "Outbound to $maName. SCIM provisioning or LCW custom task with Logic App." -Force
        $sr | Add-Member -NotePropertyName Confidence -NotePropertyValue 'Partial Equivalent' -Force
        $sr | Add-Member -NotePropertyName FullRec -NotePropertyValue (New-FullRec -Title 'Configure Outbound Provisioning' -Description $srDesc -Steps @(
            "1. The MIM Sync Rule provisions outbound to '$maName'.",
            '2. Option A - SCIM Provisioning (if target supports SCIM):',
            '   - Configure Enterprise App with provisioning enabled.',
            '   - Map attributes from Entra user to target app schema.',
            '   - Configure scoping filters matching MIM SR connector filter.',
            '3. Option B - Lifecycle Workflow + custom task extension (for non-SCIM targets):',
            '   - Create a LCW with trigger matching the provisioning event.',
            '   - Add a custom task extension (Logic App) that calls the target system API.',
            '   - Logic App actions: HTTP calls to target system, data transformation, error handling.',
            '   - Use Managed Identity for authentication to Azure services.',
            '4. Configure provisioning scope: Sync assigned users only, or all users matching filter.',
            '5. Map MIM SR attribute flows to provisioning attribute mappings.'
        ) -Details @(
            'SCIM provisioning is preferred for SaaS apps: automatic user lifecycle, attribute mapping, on-demand provisioning.',
            'For on-premises apps: Use Application Proxy + provisioning or the on-premises SCIM connector.',
            "For custom APIs: Lifecycle Workflow with Logic App custom task provides full flexibility for non-standard targets.",
            'Gallery apps often have pre-built provisioning connectors with predefined attribute mappings.'
        ) -Template 'SCIM') -Force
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
        $h += "<div class='fr-desc'><h5>What This Component Does (Current MIM Behavior)</h5><p>$([System.Web.HttpUtility]::HtmlEncode($fr.Description))</p></div>"
    }
    $h += '<div class="fr-steps"><h5>Entra ID Recommendation</h5><ol>'
    foreach ($step in $fr.Steps) { $h += "<li>$([System.Web.HttpUtility]::HtmlEncode($step))</li>" }
    $h += '</ol></div>'
    if ($fr.Details -and $fr.Details.Count -gt 0) {
        $h += '<div class="fr-details"><h5>Additional Details</h5><ul>'
        foreach ($d in $fr.Details) { $h += "<li>$([System.Web.HttpUtility]::HtmlEncode($d))</li>" }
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
.clk{cursor:pointer}
@media print{nav{display:none}.tw{max-height:none;overflow:visible}}
</style></head><body>
<nav><span class="nav-t">MIM &rarr; Entra ID Migration</span>
<a href="#dash">Dashboard</a><a href="#attrs">Attributes</a><a href="#mprs">MPRs</a><a href="#wfs">Workflows</a><a href="#sets">Sets</a><a href="#srs">Sync Rules</a><a href="#gaps">Gaps</a></nav>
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

# MPRs
[void]$sb.Append("<h2 id='mprs'>Management Policy Rules ($($customMprs.Count))</h2>")
[void]$sb.Append('<input type="text" class="sb" placeholder="Search MPRs..." onkeyup="ft(this,''mt'')">')
[void]$sb.Append('<div class="tw"><table id="mt"><thead><tr><th>Name</th><th>Type</th><th>Action</th><th>Grant</th><th>Recommendation</th><th>Justification</th><th>Conf</th></tr></thead><tbody>')
foreach ($m in $customMprs) {
    $tb = if ($m.MPRType -eq 'Request') { '<span class="badge badge-req">Request</span>' } else { '<span class="badge badge-st">SetTrans</span>' }
    $gr = if ($m.GrantRight -match 'True') { 'Yes' } else { 'No' }
    [void]$sb.Append("<tr class='clk' data-id='$($m.ComponentId)' onclick='td(this)'><td>$([System.Web.HttpUtility]::HtmlEncode($m.DisplayName))</td><td>$tb</td><td>$($m.ActionType)</td><td>$gr</td><td>$([System.Web.HttpUtility]::HtmlEncode($m.Recommendation))</td><td>$([System.Web.HttpUtility]::HtmlEncode($m.Justification))</td><td>$(Badge $m.Confidence)</td></tr>")
    # Detail panel with full recommendation and related components
    $frHtml = Render-FullRec $m.FullRec
    $rh = ''; $relCount = 0; $maxRel = 20
    if ($m.ActionWorkflows) {
        foreach ($ref in ($m.ActionWorkflows -split '\|')) {
            if ($relCount -ge $maxRel) { break }
            $ref = $ref.Trim() -replace 'urn:uuid:',''
            $wo = $customWfs | Where-Object { $_.ObjectGuid -eq $ref } | Select-Object -First 1
            if ($wo) { $rh += Render-RelLink $wo.ComponentId $wo.DisplayName 'badge-act' 'ActionWF' $wo.Recommendation $wo.Confidence; $relCount++ }
            else {
                $wn = if ($guidToName.ContainsKey($ref)) { $guidToName[$ref] } else { $ref.Substring(0,[Math]::Min(8,$ref.Length)) }
                $rh += "<li><span class='badge badge-act'>ActionWF</span> $([System.Web.HttpUtility]::HtmlEncode($wn)) <span class='rel-rec'>Built-in workflow</span></li>"; $relCount++
            }
        }
    }
    if ($m.AuthorizationWorkflows) {
        foreach ($ref in ($m.AuthorizationWorkflows -split '\|')) {
            if ($relCount -ge $maxRel) { break }
            $ref = $ref.Trim() -replace 'urn:uuid:',''
            $wo = $customWfs | Where-Object { $_.ObjectGuid -eq $ref } | Select-Object -First 1
            if ($wo) { $rh += Render-RelLink $wo.ComponentId $wo.DisplayName 'badge-st' 'AuthZWF' $wo.Recommendation $wo.Confidence; $relCount++ }
        }
    }
    if ($m.AuthenticationWorkflows) {
        foreach ($ref in ($m.AuthenticationWorkflows -split '\|')) {
            if ($relCount -ge $maxRel) { break }
            $ref = $ref.Trim() -replace 'urn:uuid:',''
            $wo = $customWfs | Where-Object { $_.ObjectGuid -eq $ref } | Select-Object -First 1
            if ($wo) { $rh += Render-RelLink $wo.ComponentId $wo.DisplayName 'badge-review' 'AuthNWF' $wo.Recommendation $wo.Confidence; $relCount++ }
        }
    }
    foreach ($sf in @('PrincipalSet','ResourceCurrentSet','ResourceFinalSet')) {
        if ($relCount -ge $maxRel) { break }
        $sref = $m.$sf
        if ($sref) {
            $sref = $sref -replace 'urn:uuid:',''
            $so = $customSets | Where-Object { $_.ObjectGuid -eq $sref } | Select-Object -First 1
            if ($so) { $rh += Render-RelLink $so.ComponentId $so.DisplayName 'badge-st' $sf $so.Recommendation $so.Confidence; $relCount++ }
            else {
                $sn = if ($guidToName.ContainsKey($sref)) { $guidToName[$sref] } else { $sref.Substring(0,[Math]::Min(8,$sref.Length)) }
                $rh += "<li><span class='badge badge-st'>$sf</span> $([System.Web.HttpUtility]::HtmlEncode($sn)) <span class='rel-rec'>Built-in set</span></li>"; $relCount++
            }
        }
    }
    if (-not $rh) { $rh = '<li>No related components</li>' }
    [void]$sb.Append("<tr class='dp'><td colspan='7'><div class='dc'>$frHtml<h4>Related Components</h4><ul class='rl'>$rh</ul></div></td></tr>")
}
[void]$sb.Append('</tbody></table></div>')

# WORKFLOWS
[void]$sb.Append("<h2 id='wfs'>Workflows ($($customWfs.Count))</h2>")
[void]$sb.Append('<input type="text" class="sb" placeholder="Search workflows..." onkeyup="ft(this,''wt'')">')
[void]$sb.Append('<div class="tw"><table id="wt"><thead><tr><th>Name</th><th>Phase</th><th>Activities</th><th>Script</th><th>Recommendation</th><th>Justification</th><th>Conf</th></tr></thead><tbody>')
foreach ($w in $customWfs) {
    $scr = if ($w.HasEmbeddedScript -eq 'Yes') { '<span class="badge badge-scr">Script</span>' } else { '-' }
    [void]$sb.Append("<tr class='clk' data-id='$($w.ComponentId)' onclick='td(this)'><td>$([System.Web.HttpUtility]::HtmlEncode($w.DisplayName))</td><td>$($w.WorkflowType)</td><td>$($w.Activities)</td><td>$scr</td><td>$([System.Web.HttpUtility]::HtmlEncode($w.Recommendation))</td><td>$([System.Web.HttpUtility]::HtmlEncode($w.Justification))</td><td>$(Badge $w.Confidence)</td></tr>")
    # Detail panel — use precomputed maps for richer relationships
    $frHtml = Render-FullRec $w.FullRec
    $rh = ''; $relCount = 0; $maxRel = 20
    # Related MPRs (precomputed)
    $relMprs2 = if ($w.ObjectGuid -and $wfGuidToMprs.ContainsKey($w.ObjectGuid)) { $wfGuidToMprs[$w.ObjectGuid] } else { @() }
    foreach ($rm in $relMprs2) { if ($relCount -ge $maxRel) { break }; $rh += Render-RelLink $rm.ComponentId $rm.DisplayName 'badge-req' 'MPR' $rm.Recommendation $rm.Confidence; $relCount++ }
    # Related Sets (precomputed via MPR chain)
    $relSets2 = if ($w.ObjectGuid -and $wfGuidToSets.ContainsKey($w.ObjectGuid)) { $wfGuidToSets[$w.ObjectGuid] } else { @() }
    foreach ($rs in $relSets2) { if ($relCount -ge $maxRel) { break }; $rh += Render-RelLink $rs.ComponentId $rs.DisplayName 'badge-st' 'Set' $rs.Recommendation $rs.Confidence; $relCount++ }
    # Related Sync Rules (precomputed from XOML refs)
    if ($w.ObjectGuid -and $wfGuidToSyncRules.ContainsKey($w.ObjectGuid)) {
        foreach ($srRef in $wfGuidToSyncRules[$w.ObjectGuid]) {
            if ($relCount -ge $maxRel) { break }
            $srObj = $syncRules | Where-Object { $_.DisplayName -eq $srRef -or $_.ObjectID -eq $srRef } | Select-Object -First 1
            if ($srObj) { $rh += "<li><span class='badge badge-direct'>SyncRule</span> $([System.Web.HttpUtility]::HtmlEncode($srObj.DisplayName)) <span class='rel-rec'>$($srObj.Recommendation)</span> $(Badge $srObj.Confidence)</li>" }
            else { $rh += "<li><span class='badge badge-direct'>SyncRule</span> $([System.Web.HttpUtility]::HtmlEncode($srRef))</li>" }
            $relCount++
        }
    }
    $totalRel2 = @($relMprs2).Count + @($relSets2).Count + $(if ($w.ObjectGuid -and $wfGuidToSyncRules.ContainsKey($w.ObjectGuid)) { $wfGuidToSyncRules[$w.ObjectGuid].Count } else { 0 })
    if ($relCount -ge $maxRel -and $totalRel2 -gt $maxRel) { $rh += "<li><em>Showing $maxRel of $totalRel2 related components</em></li>" }
    if (-not $rh) { $rh = '<li>No related components</li>' }
    $attrHtml = if ($w.ReferencedAttributes) { "<h4>Referenced Attributes</h4><p class='rel-rec'>$([System.Web.HttpUtility]::HtmlEncode($w.ReferencedAttributes))</p>" } else { '' }
    [void]$sb.Append("<tr class='dp'><td colspan='7'><div class='dc'>$frHtml$attrHtml<h4>Related Components</h4><ul class='rl'>$rh</ul></div></td></tr>")
}
[void]$sb.Append('</tbody></table></div>')

# SETS
[void]$sb.Append("<h2 id='sets'>Sets ($($customSets.Count))</h2>")
[void]$sb.Append('<input type="text" class="sb" placeholder="Search sets..." onkeyup="ft(this,''st'')">')
[void]$sb.Append('<div class="tw"><table id="st"><thead><tr><th>Name</th><th>Type</th><th>Filter Attrs</th><th>Recommendation</th><th>Justification</th><th>Conf</th></tr></thead><tbody>')
foreach ($s in $customSets) {
    [void]$sb.Append("<tr class='clk' data-id='$($s.ComponentId)' onclick='td(this)'><td>$([System.Web.HttpUtility]::HtmlEncode($s.DisplayName))</td><td>$($s.MembershipType)</td><td>$($s.ReferencedAttributes)</td><td>$([System.Web.HttpUtility]::HtmlEncode($s.Recommendation))</td><td>$([System.Web.HttpUtility]::HtmlEncode($s.Justification))</td><td>$(Badge $s.Confidence)</td></tr>")
    # Detail panel — precomputed relationships
    $frHtml = Render-FullRec $s.FullRec
    $rh = ''; $relCount = 0; $maxRel = 20
    # Related MPRs (precomputed)
    $relMprs3 = if ($s.ObjectGuid -and $setGuidToMprs.ContainsKey($s.ObjectGuid)) { $setGuidToMprs[$s.ObjectGuid] } else { @() }
    foreach ($rm in $relMprs3) { if ($relCount -ge $maxRel) { break }; $rh += Render-RelLink $rm.ComponentId $rm.DisplayName 'badge-req' 'MPR' $rm.Recommendation $rm.Confidence; $relCount++ }
    # Related Workflows (via MPRs that use this set → their action workflows)
    $relWfViaSet = [System.Collections.Generic.List[object]]::new()
    foreach ($rm in $relMprs3) {
        if ($rm.ActionWorkflows) {
            foreach ($wref in ($rm.ActionWorkflows -split '\|')) {
                $wref = $wref.Trim() -replace 'urn:uuid:',''
                $matchWf = $customWfs | Where-Object { $_.ObjectGuid -eq $wref } | Select-Object -First 1
                if ($matchWf -and $relWfViaSet.IndexOf($matchWf) -lt 0) { $relWfViaSet.Add($matchWf) }
            }
        }
    }
    foreach ($rw in $relWfViaSet) { if ($relCount -ge $maxRel) { break }; $rh += Render-RelLink $rw.ComponentId $rw.DisplayName 'badge-act' 'Workflow' $rw.Recommendation $rw.Confidence; $relCount++ }
    $totalRel3 = @($relMprs3).Count + $relWfViaSet.Count
    if ($relCount -ge $maxRel -and $totalRel3 -gt $maxRel) { $rh += "<li><em>Showing $maxRel of $totalRel3 related components</em></li>" }
    if (-not $rh) { $rh = '<li>No related components</li>' }
    [void]$sb.Append("<tr class='dp'><td colspan='6'><div class='dc'>$frHtml<h4>Related Components</h4><ul class='rl'>$rh</ul></div></td></tr>")
}
[void]$sb.Append('</tbody></table></div>')

# SYNC RULES
[void]$sb.Append("<h2 id='srs'>Synchronization Rules ($($syncRules.Count))</h2>")
[void]$sb.Append('<div class="tw"><table><thead><tr><th>Name</th><th>Direction</th><th>System</th><th>Objects</th><th>Recommendation</th><th>Justification</th><th>Conf</th></tr></thead><tbody>')
foreach ($sr in $syncRules) {
    [void]$sb.Append("<tr><td>$([System.Web.HttpUtility]::HtmlEncode($sr.DisplayName))</td><td>$($sr.Direction)</td><td>$($sr.ConnectedSystemName)</td><td>$($sr.ConnectedObjectType) &rarr; $($sr.MetaverseObjectType)</td><td>$([System.Web.HttpUtility]::HtmlEncode($sr.Recommendation))</td><td>$([System.Web.HttpUtility]::HtmlEncode($sr.Justification))</td><td>$(Badge $sr.Confidence)</td></tr>")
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
