<#
.SYNOPSIS
    Shows month-to-date Azure cost for a subscription, in its billing currency.

.DESCRIPTION
    Bootstraps the Az.CostManagement module if missing, then queries Cost
    Management for spend from the 1st of the current month up to today.

    NOTE: Azure reports in the account's BILLING CURRENCY. This script does not
    convert currencies. If the billing currency is not GBP, the figure is NOT
    in GBP and no native cmdlet will convert it to match your invoice.

.PARAMETER SubscriptionId
    Subscription to query. Defaults to the current Az context.

.PARAMETER CostType
    ActualCost (default) or AmortizedCost. Use AmortizedCost if you have
    reservations / savings plans and want costs spread rather than lumped on
    the purchase date.

.EXAMPLE
    ./Get-MonthToDateCost.ps1
    ./Get-MonthToDateCost.ps1 -SubscriptionId <guid> -CostType AmortizedCost
#>

[CmdletBinding()]
param(
    [string]$SubscriptionId,
    [ValidateSet('ActualCost', 'AmortizedCost')]
    [string]$CostType = 'ActualCost'
)

$ErrorActionPreference = 'Stop'

# --- 1. Ensure Az.CostManagement is available (idempotent bootstrap) -----------
if (-not (Get-Module -ListAvailable -Name Az.CostManagement)) {
    Write-Host "Az.CostManagement not found. Attempting install (CurrentUser scope)..." -ForegroundColor Yellow

    # Windows PowerShell 5.1 often needs TLS 1.2 forced for the gallery
    try {
        [Net.ServicePointManager]::SecurityProtocol =
            [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    } catch { }

    try {
        Install-Module Az.CostManagement -Scope CurrentUser -Force -AllowClobber
    }
    catch {
        Write-Error @"
Failed to install Az.CostManagement: $($_.Exception.Message)

If this is a network/proxy error rather than 'not found', PSGallery is likely
blocked in this environment. Options:
  - Reach PSGallery (or an internal NuGet mirror) through the corporate proxy, or
  - Install offline from a downloaded .nupkg via Register-PSRepository / Save-Module.
"@
        return
    }
}

Import-Module Az.CostManagement -ErrorAction Stop

# --- 2. Ensure a sign-in context ---------------------------------------------
if (-not (Get-AzContext)) {
    Connect-AzAccount | Out-Null
}

if ($SubscriptionId) {
    Set-AzContext -Subscription $SubscriptionId | Out-Null
}

$ctx   = Get-AzContext
$subId = $ctx.Subscription.Id
$scope = "subscriptions/$subId"

# --- 3. Build and run the month-to-date query --------------------------------
$from = (Get-Date -Day 1).Date   # 1st of current month, 00:00
$to   = (Get-Date).Date          # today, 00:00

$result = Invoke-AzCostManagementQuery `
    -Scope $scope `
    -Type $CostType `
    -Timeframe Custom `
    -TimePeriodFrom $from `
    -TimePeriodTo $to `
    -DatasetGranularity None `
    -DatasetAggregation @{ totalCost = @{ name = 'Cost'; function = 'Sum' } }

if (-not $result.Row -or $result.Row.Count -eq 0) {
    Write-Warning "No cost data for $($from.ToString('yyyy-MM-dd')) to $($to.ToString('yyyy-MM-dd')). Cost data can lag 8-24h, and Cost Management Reader RBAC is required at this scope."
    return
}

# --- 4. Parse (map columns by name; order is not guaranteed) ------------------
$idx = @{}
for ($i = 0; $i -lt $result.Column.Count; $i++) { $idx[$result.Column[$i].Name] = $i }

if (-not $idx.ContainsKey('Cost')) {
    # Some EA scopes expose PreTaxCost instead of Cost
    Write-Warning "Column 'Cost' not returned. Re-run with aggregation name 'PreTaxCost' if this is an EA scope. Columns seen: $($result.Column.Name -join ', ')"
    return
}

$row      = $result.Row[0]
$cost     = [math]::Round([decimal]$row[$idx['Cost']], 2)
$currency = $row[$idx['Currency']]

[pscustomobject]@{
    Subscription = $ctx.Subscription.Name
    CostType     = $CostType
    PeriodFrom   = $from.ToString('yyyy-MM-dd')
    PeriodTo     = $to.ToString('yyyy-MM-dd')
    Cost         = $cost
    Currency     = $currency
} | Format-Table -AutoSize

if ($currency -ne 'GBP') {
    Write-Warning "Billing currency is $currency, NOT GBP. Azure does not convert this; the figure above is not in GBP."
}
